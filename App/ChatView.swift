import SwiftUI
import AVFoundation

struct ChatBubble: Identifiable {
    let id = UUID()
    let mine: Bool
    var text: String
    var audioURL: URL?
    var speaking = false
}

@MainActor
final class ChatModel: ObservableObject {
    @Published var bubbles: [ChatBubble] = []
    @Published var input = ""
    @Published var waiting = false
    @Published var connected = false
    @Published var keyText: String {
        didSet { UserDefaults.standard.set(keyText, forKey: "relayKey") }
    }

    private let model: TrialViewModel
    private var streamTask: Task<Void, Never>?
    private var synthChain: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playContinuation: CheckedContinuation<Void, Never>?

    init(model: TrialViewModel) {
        self.model = model
        keyText = UserDefaults.standard.string(forKey: "relayKey") ?? ""
    }

    var hasKey: Bool { RelayCrypto(base64: keyText) != nil }

    func start() {
        guard streamTask == nil, let crypto = RelayCrypto(base64: keyText) else { return }
        let client = RelayClient(crypto: crypto)
        connected = true
        streamTask = Task {
            await client.streamDown { [weak self] msg in
                Task { @MainActor in self?.handle(msg) }
            }
        }
        if model.ready && !model.warmed { model.preload() }
    }

    func restart() {
        streamTask?.cancel()
        streamTask = nil
        connected = false
        start()
    }

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let crypto = RelayCrypto(base64: keyText) else { return }
        input = ""
        bubbles.append(ChatBubble(mine: true, text: text))
        waiting = true
        let id = UUID().uuidString
        let client = RelayClient(crypto: crypto)
        Task { await client.postUp(["t": "msg", "id": id, "text": text, "ts": Int(Date().timeIntervalSince1970 * 1000)]) }
    }

    private func handle(_ msg: [String: Any]) {
        guard let type = msg["t"] as? String else { return }
        if type == "done" { waiting = false; return }
        guard type == "sent", let text = msg["text"] as? String else { return }
        let style = msg["style"] as? String ?? ""
        let seed = UInt32(truncatingIfNeeded: (msg["seed"] as? NSNumber)?.int64Value ?? 11)
        bubbles.append(ChatBubble(mine: false, text: text))
        let index = bubbles.count - 1
        let previous = synthChain
        synthChain = Task {
            await previous?.value
            await speak(text: text, style: style, seed: seed, bubbleIndex: index)
        }
    }

    private func speak(text: String, style: String, seed: UInt32, bubbleIndex: Int) async {
        do {
            let url = try await model.synthesizeChat(text: text, style: style, seed: seed)
            if bubbles.indices.contains(bubbleIndex) { bubbles[bubbleIndex].audioURL = url }
            await play(url)
        } catch {
            // Keep the text bubble even if synthesis fails.
        }
    }

    func replay(_ bubble: ChatBubble) {
        guard let url = bubble.audioURL else { return }
        let previous = synthChain
        synthChain = Task {
            await previous?.value
            await play(url)
        }
    }

    private func play(_ url: URL) async {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        try? session.setActive(true)
        #endif
        guard let audio = try? AVAudioPlayer(contentsOf: url) else { return }
        player = audio
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            playContinuation = cont
            audio.delegate = PlayerDelegate.shared
            PlayerDelegate.shared.onFinish = { [weak self] in
                self?.playContinuation?.resume()
                self?.playContinuation = nil
            }
            if !audio.play() {
                playContinuation?.resume()
                playContinuation = nil
            }
        }
        player = nil
    }
}

private final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    static let shared = PlayerDelegate()
    var onFinish: (() -> Void)?
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish?() }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { onFinish?() }
}

struct ChatView: View {
    @ObservedObject var model: TrialViewModel
    @StateObject private var chat: ChatModel
    @State private var showingKey = false

    init(model: TrialViewModel) {
        self.model = model
        _chat = StateObject(wrappedValue: ChatModel(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(chat.bubbles) { bubble in
                            bubbleView(bubble).id(bubble.id)
                        }
                        if chat.waiting {
                            HStack { ProgressView(); Text("考え中…").foregroundStyle(.secondary) }
                        }
                    }
                    .padding()
                }
                .onChange(of: chat.bubbles.count) { _, _ in
                    if let last = chat.bubbles.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("詩織に話しかける", text: $chat.input, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                Button("送信") { chat.send() }
                    .disabled(!chat.hasKey || chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(10)
        }
        .navigationTitle("詩織と話す")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingKey = true } label: { Image(systemName: "key") }
            }
        }
        .sheet(isPresented: $showingKey) {
            NavigationStack {
                Form {
                    Section("連携キー") {
                        TextField("キーを貼り付け", text: $chat.keyText, axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Text(chat.hasKey ? "キーは有効です。" : "キーが未設定か、形式が違います。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("設定")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完了") { showingKey = false; chat.restart() }
                    }
                }
            }
        }
        .onAppear { chat.start() }
    }

    @ViewBuilder
    private func bubbleView(_ bubble: ChatBubble) -> some View {
        HStack {
            if bubble.mine { Spacer(minLength: 40) }
            VStack(alignment: bubble.mine ? .trailing : .leading, spacing: 4) {
                Text(bubble.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(bubble.mine ? Color.accentColor : Color.secondary.opacity(0.18))
                    .foregroundStyle(bubble.mine ? Color.white : Color.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                if !bubble.mine, bubble.audioURL != nil {
                    Button { chat.replay(bubble) } label: {
                        Label("もう一度聞く", systemImage: "play.circle")
                            .font(.caption)
                    }
                }
            }
            if !bubble.mine { Spacer(minLength: 40) }
        }
    }
}
