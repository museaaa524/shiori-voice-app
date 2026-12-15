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
    var date = Date()
}

extension Color {
    static let lineBG = Color(red: 0.067, green: 0.067, blue: 0.067)
    static let lineGreen = Color(red: 0.553, green: 0.878, blue: 0.333)
    static let lineHeader = Color(red: 0.067, green: 0.067, blue: 0.067)
    static let lineOther = Color(red: 0.173, green: 0.173, blue: 0.180)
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
        bubbles = Self.loadHistory()
    }

    // Conversation persists across app restarts; only the user's reset clears it.
    private struct StoredBubble: Codable {
        var mine: Bool
        var text: String
        var mediaCode: String?
        var audioPath: String?
        var date: Date
    }
    private static var historyURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("chat_history.json")
    }
    private static func loadHistory() -> [ChatBubble] {
        guard let data = try? Data(contentsOf: historyURL),
              let stored = try? JSONDecoder().decode([StoredBubble].self, from: data) else { return [] }
        return stored.map { s in
            var b = ChatBubble(mine: s.mine, text: s.text, mediaCode: s.mediaCode)
            b.date = s.date
            if let p = s.audioPath, FileManager.default.fileExists(atPath: p) {
                b.audioURL = URL(fileURLWithPath: p)
            }
            return b
        }
    }
    func saveHistory() {
        let stored = bubbles.map {
            StoredBubble(mine: $0.mine, text: $0.text, mediaCode: $0.mediaCode,
                         audioPath: $0.audioURL?.path, date: $0.date)
        }
        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: Self.historyURL, options: .atomic)
        }
    }
    func resetConversation() {
        bubbles = []
        waiting = false
        heat = 0
        try? FileManager.default.removeItem(at: Self.historyURL)
        if let crypto = RelayCrypto(base64: keyText) {
            let client = RelayClient(crypto: crypto)
            Task { await client.postUp(["t": "reset", "ts": Int(Date().timeIntervalSince1970 * 1000)]) }
        }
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
        saveHistory()
        waiting = true
        let id = UUID().uuidString
        let client = RelayClient(crypto: crypto)
        Task { await client.postUp(["t": "msg", "id": id, "text": text, "ts": Int(Date().timeIntervalSince1970 * 1000)]) }
    }

    private func handle(_ msg: [String: Any]) {
        guard let type = msg["t"] as? String else { return }
        if type == "done" { waiting = false; return }
        guard type == "sent" else { return }
        let text = msg["text"] as? String ?? 
        let style = msg["style"] as? String ?? ""
        let seed = UInt32(truncatingIfNeeded: (msg["seed"] as? NSNumber)?.int64Value ?? 11)
        let media = msg["media"] as? String
        if let media { updateHeat(media: media) }
        bubbles.append(ChatBubble(mine: false, text: text, mediaCode: media))
        saveHistory()
        if text.isEmpty { return }
        let index = bubbles.count - 1
        let previous = synthChain
        if let shelf = msg["shelf"] as? String, let url = MediaStore.url(for: "shelf-\(shelf)") {
            if bubbles.indices.contains(index) { bubbles[index].audioURL = url; saveHistory() }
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
            if bubbles.indices.contains(bubbleIndex) { bubbles[bubbleIndex].audioURL = url; saveHistory() }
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
    @State private var showingResetConfirm = false
    @State private var mediaCount = MediaStore.count
    @State private var fullscreenMedia: FullscreenMedia?

    struct FullscreenMedia: Identifiable {
        let id = UUID()
        let url: URL
    }

    @ViewBuilder
    private func avatarView(size: CGFloat) -> some View {
        if let url = MediaStore.url(for: "avatar"), let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img)
                .resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            Circle()
                .fill(Color.white.opacity(0.7))
                .frame(width: size, height: size)
                .overlay(Image(systemName: "person.fill").foregroundStyle(Color.secondary))
        }
    }

    private func dateLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M/d(E)"
        return f.string(from: date)
    }

    private func timeLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "H:mm"
        return f.string(from: date)
    }

    init(model: TrialViewModel) {
        self.model = model
        _chat = StateObject(wrappedValue: ChatModel(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(chat.bubbles.enumerated()), id: \.element.id) { idx, bubble in
                            if idx == 0 || !Calendar.current.isDate(bubble.date, inSameDayAs: chat.bubbles[idx - 1].date) {
                                HStack {
                                    Spacer()
                                    Text(dateLabel(bubble.date))
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.white)
                                        .padding(.horizontal, 10).padding(.vertical, 3)
                                        .background(Color.black.opacity(0.25))
                                        .clipShape(Capsule())
                                    Spacer()
                                }
                            }
                            bubbleView(bubble, showName: idx == 0 || chat.bubbles[idx - 1].mine).id(bubble.id)
                        }
                        if chat.waiting {
                            HStack(alignment: .top, spacing: 6) {
                                avatarView(size: 36)
                                Text("…")
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(Color.lineOther)
                                    .foregroundStyle(Color.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 18))
                                Spacer()
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
                }
                .background(Color.lineBG)
                .defaultScrollAnchor(.bottom)
                .onChange(of: chat.bubbles.count) { _, _ in
                    if let last = chat.bubbles.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onChange(of: inputFocused) { _, focused in
                    if focused, let last = chat.bubbles.last {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
                .onChange(of: chat.waiting) { _, _ in
                    if let last = chat.bubbles.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded {
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            HStack(spacing: 8) {
                TextField("メッセージを入力", text: $chat.input, axis: .vertical)
                    .foregroundStyle(Color.white)
                    .tint(Color.lineGreen)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.lineOther)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .lineLimit(1...4)
                    .focused($inputFocused)
                Button {
                    chat.send(); inputFocused = false
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary.opacity(0.4) : Color.lineGreen)
                }
                .disabled(!chat.hasKey || chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.lineBG)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.lineHeader, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Text("詩織").font(.headline).foregroundStyle(Color.white)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showingKey = true } label: {
                    Image(systemName: "gearshape").foregroundStyle(Color.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $fullscreenMedia) { item in
            MediaFullscreenView(url: item.url)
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
                        Text("kb10（長押しコピー）")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("モデル") {
                        Button("モデルフォルダを取り込む") { showingModelImporter = true }
                        Text("Models-INT8 フォルダを選ぶと、アプリ内に取り込みます。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("会話") {
                        Button("会話をリセット", role: .destructive) { showingResetConfirm = true }
                        Text("会話ログと詩織の記憶（直近の流れ）を消して、最初から始めます。")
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
                .confirmationDialog("会話をリセットしますか？", isPresented: $showingResetConfirm, titleVisibility: .visible) {
                    Button("リセットする", role: .destructive) {
                        chat.resetConversation()
                        showingKey = false
                    }
                    Button("やめる", role: .cancel) {}
                } message: {
                    Text("会話ログが消えて、詩織との会話が最初からになります。")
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
    private func bubbleView(_ bubble: ChatBubble, showName: Bool) -> some View {
        if bubble.mine {
            HStack(alignment: .bottom, spacing: 4) {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("既読").font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.9))
                    Text(timeLabel(bubble.date)).font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.9))
                }
                Text(bubble.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.lineGreen)
                    .foregroundStyle(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
            }
        } else {
            HStack(alignment: .top, spacing: 6) {
                avatarView(size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    if showName {
                        Text("詩織").font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.95))
                    }
                    if let code = bubble.mediaCode, let url = MediaStore.url(for: code) {
                        mediaView(url)
                            .onTapGesture { fullscreenMedia = FullscreenMedia(url: url) }
                    }
                    HStack(alignment: .bottom, spacing: 4) {
                        if !bubble.text.isEmpty {
                        Text(bubble.text)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color.lineOther)
                            .foregroundStyle(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .contextMenu {
                                Button { UIPasteboard.general.string = bubble.text } label: { Label("コピー", systemImage: "doc.on.doc") }
                            }
                        }
                        Text(timeLabel(bubble.date)).font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.9))
                    }
                    if bubble.audioURL != nil {
                        Button { chat.replay(bubble) } label: {
                            Label("もう一度聞く", systemImage: "play.circle")
                                .font(.caption)
                                .foregroundStyle(Color.white)
                        }
                    }
                }
                Spacer(minLength: 60)
            }
        }
    }

    @ViewBuilder
    private func mediaView(_ url: URL) -> some View {
        if ["mp4", "mov"].contains(url.pathExtension.lowercased()) {
            LoopingVideoView(url: url)
                .frame(maxWidth: 240)
                .aspectRatio(3/4, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14))
        } else if let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 240)
                .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }
}

struct MediaFullscreenView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var player = AVPlayer()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ["mp4", "mov"].contains(url.pathExtension.lowercased()) {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                    .onAppear {
                        player.replaceCurrentItem(with: AVPlayerItem(url: url))
                        player.play()
                    }
                    .onDisappear { player.pause() }
            } else if let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img)
                    .resizable().scaledToFit()
                    .scaleEffect(scale)
                    .gesture(MagnificationGesture()
                        .onChanged { v in scale = lastScale * v }
                        .onEnded { _ in lastScale = scale })
                    .onTapGesture(count: 2) {
                        scale = scale > 1 ? 1 : 2
                        lastScale = scale
                    }
            }
            VStack {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(Color.white.opacity(0.9))
                    }
                    .padding()
                }
                Spacer()
            }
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
