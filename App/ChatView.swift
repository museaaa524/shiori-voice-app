import SwiftUI
import AVFoundation
import AVKit

struct ChatBubble: Identifiable {
    let id = UUID()
    let mine: Bool
    var text: String
    var audioURL: URL?
    var speaking = false
    var mediaCode: String?
}

// Local media pack (photos/videos) imported once from Files into the app's
// own storage. The relay only sends a code name; media never leaves the phone.
enum MediaStore {
    static var dir: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("Media", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func url(for code: String) -> URL? {
        for ext in ["jpg", "jpeg", "png", "mp4", "mov", "mp3", "m4a", "wav"] {
            let u = dir.appendingPathComponent("\(code).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }
    static var count: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? 0
    }
    static func importFolder(_ folder: URL) -> Int {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        var copied = 0
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            let ext = item.pathExtension.lowercased()
            guard ["jpg", "jpeg", "png", "mp4", "mov", "mp3", "m4a", "wav"].contains(ext) else { continue }
            let dest = dir.appendingPathComponent(item.lastPathComponent)
            try? fm.removeItem(at: dest)
            if (try? fm.copyItem(at: item, to: dest)) != nil { copied += 1 }
        }
        return copied
    }
}

// Imports a model bundle folder (Models-INT8) picked in Files into
// Documents/Models-INT8, where TrialViewModel's manual scan finds it.
enum ModelImport {
    static func importFolder(_ folder: URL) {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Accept either the Models-INT8 folder itself or a parent containing it.
        var source = folder
        let nested = folder.appendingPathComponent("Models-INT8", isDirectory: true)
        if fm.fileExists(atPath: nested.path) { source = nested }
        let dest = docs.appendingPathComponent("Models-INT8", isDirectory: true)
        try? fm.removeItem(at: dest)
        try? fm.copyItem(at: source, to: dest)
    }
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
    // Conversation heat for instant shelf reactions: 0 soft, 1 mid, 2 hot, 3 afterglow.
    private var heat = 0
    private var ackIndex = 0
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
        let media = msg["media"] as? String
        if let media { updateHeat(media: media) }
        bubbles.append(ChatBubble(mine: false, text: text, mediaCode: media))
        let index = bubbles.count - 1
        let previous = synthChain
        if let shelf = msg["shelf"] as? String, let url = MediaStore.url(for: "shelf-\(shelf)") {
            if bubbles.indices.contains(index) { bubbles[index].audioURL = url }
            synthChain = Task {
                await previous?.value
                await play(url)
            }
        } else {
            synthChain = Task {
                await previous?.value
                await speak(text: text, style: style, seed: seed, bubbleIndex: index)
            }
        }
    }

    private func updateHeat(media: String) {
        if media.hasPrefix("f") { heat = 3 }
        else if media.hasPrefix("e") || media.hasPrefix("act-") { heat = 2 }
        else if media.hasPrefix("c") || media.hasPrefix("d") || media.hasPrefix("morph-") { heat = max(heat == 3 ? 0 : heat, 1) }
    }

    // (No instant ack: shelf clips play only when the reply itself uses one.)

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
    @State private var inputExpanded = true
    @FocusState private var inputFocused: Bool
    @State private var importingMedia = false
    @State private var showingModelImporter = false
    @State private var mediaCount = MediaStore.count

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
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded {
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            Divider()
            HStack(spacing: 8) {
                TextField("詩織に話しかける", text: $chat.input, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                Button("送信") { chat.send(); inputFocused = false }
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
                    Section("版") {
                        Text("kb6（動画と送信の修正）")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("モデル") {
                        Button("モデルフォルダを取り込む") { showingModelImporter = true }
                        Text("Models-INT8 フォルダを選ぶと、アプリ内に取り込みます。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("素材パック") {
                        Button("素材フォルダを取り込む") { importingMedia = true }
                        Text("取り込み済み: \(mediaCount) 件")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .fileImporter(isPresented: $importingMedia, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result {
                        _ = MediaStore.importFolder(url)
                        mediaCount = MediaStore.count
                    }
                }
                .fileImporter(isPresented: $showingModelImporter, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result {
                        ModelImport.importFolder(url)
                        model.refreshModels()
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
                if let code = bubble.mediaCode, let url = MediaStore.url(for: code) {
                    mediaView(url)
                }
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

    @ViewBuilder
    private func mediaView(_ url: URL) -> some View {
        if ["mp4", "mov"].contains(url.pathExtension.lowercased()) {
            LoopingVideoView(url: url)
                .frame(maxWidth: 260)
                .aspectRatio(3/4, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        } else if let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 260)
                .clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }
}

final class PlayerContainerView: UIView {
    let playerLayer = AVPlayerLayer()
    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

struct LoopingVideoView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        let player = AVQueuePlayer()
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        let item = AVPlayerItem(url: url)
        let looper = AVPlayerLooper(player: player, templateItem: item)
        context.coordinator.looper = looper
        context.coordinator.player = player
        view.playerLayer.player = player
        player.play()
        return view
    }
    func updateUIView(_ view: PlayerContainerView, context: Context) {
        if context.coordinator.player?.rate == 0 {
            context.coordinator.player?.play()
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator {
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
    }
}
