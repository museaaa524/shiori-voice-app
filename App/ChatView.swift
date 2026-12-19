import SwiftUI
import AVFoundation
import Speech
import CoreML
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
    @Published var callActive = false
    @Published var speaking = false
    @Published var connected = false
    @Published var keyText: String {
        didSet { UserDefaults.standard.set(keyText, forKey: "relayKey") }
    }

    private let model: TrialViewModel
    private var streamTask: Task<Void, Never>?
    private var synthChain: Task<Void, Never>?
    // Conversation heat for instant shelf reactions: 0 soft, 1 mid, 2 hot, 3 afterglow.
    private var heat = 0
    private var player: AVAudioPlayer?
    private var playContinuation: CheckedContinuation<Void, Never>?
    private var playToken = 0
    // Requests sent in the current conversation; reset clears this so late
    // sentences from a pre-reset request are ignored instead of playing.
    private var activeReqs: Set<String> = []

    // kb23 display queue: batched sentences arrive together but must still
    // appear one at a time. The next sentence displays when the previous
    // sentence's voice starts playing, or 0.8 s after it was displayed,
    // whichever comes first. The first sentence displays immediately, and
    // a sentence arriving after the gate has opened displays with no delay.
    private struct PendingSentence {
        var text: String
        var style: String
        var seed: UInt32
        var media: String?
        var shelf: String?
    }
    private var displayQueue: [PendingSentence] = []
    private var lastDisplayedAt: Date?
    private var lastPlaybackStarted = false
    private var displayGateToken = 0
    private var displayTimer: Task<Void, Never>?
    // `done` can arrive while queued sentences are still appearing; the
    // waiting indicator clears only once the queue has drained.
    private var pendingDone = false

    // Barge-in: the user started speaking over her — stop her voice now.
    func interruptPlayback() {
        playToken += 1
        synthChain?.cancel()
        synthChain = nil
        player?.stop()
        player = nil
        speaking = false
        playContinuation?.resume()
        playContinuation = nil
        // kb23: undisplayed queued sentences go too — she stops talking,
        // so they must not appear (or speak) after the interruption.
        displayQueue.removeAll()
        displayTimer?.cancel()
        displayTimer = nil
        displayGateToken += 1
        lastDisplayedAt = nil
        lastPlaybackStarted = false
        pendingDone = false
    }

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
        // Stop any voice still synthesizing or playing from before the reset.
        interruptPlayback()
        activeReqs.removeAll()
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
        // Wake the reply worker now so the first message is fast too.
        Task { await client.postUp(["t": "wake", "ts": Int(Date().timeIntervalSince1970 * 1000)]) }
        if model.ready && !model.warmed { model.preload() }
    }

    func restart() {
        streamTask?.cancel()
        streamTask = nil
        connected = false
        start()
    }

    func sendCall(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let crypto = RelayCrypto(base64: keyText) else { return }
        bubbles.append(ChatBubble(mine: true, text: text))
        saveHistory()
        waiting = true
        pendingDone = false
        // No breath ack: the full-volume breath clip after every utterance
        // read as a burst of noise (user, 2026-12-17). Status text covers it.
        let id = UUID().uuidString
        activeReqs.insert(id)
        let client = RelayClient(crypto: crypto)
        Task { await client.postUp(["t": "msg", "id": id, "text": text, "call": true, "ts": Int(Date().timeIntervalSince1970 * 1000)]) }
    }

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let crypto = RelayCrypto(base64: keyText) else { return }
        input = ""
        bubbles.append(ChatBubble(mine: true, text: text))
        saveHistory()
        waiting = true
        pendingDone = false
        let id = UUID().uuidString
        activeReqs.insert(id)
        let client = RelayClient(crypto: crypto)
        Task { await client.postUp(["t": "msg", "id": id, "text": text, "ts": Int(Date().timeIntervalSince1970 * 1000)]) }
    }

    private func handle(_ msg: [String: Any]) {
        guard let type = msg["t"] as? String else { return }
        // Ignore sentences for requests from before a reset (or unknown ids).
        if let rid = msg["id"] as? String, !activeReqs.contains(rid) { return }
        if type == "done" {
            if displayQueue.isEmpty { waiting = false } else { pendingDone = true }
            return
        }
        guard type == "sent" else { return }
        let text = msg["text"] as? String ?? ""
        let style = Self.applyEmotionTag(msg["style"] as? String ?? "")
        let seed = UInt32(truncatingIfNeeded: (msg["seed"] as? NSNumber)?.int64Value ?? 11)
        let media = msg["media"] as? String
        if let media { updateHeat(media: media) }
        // Media-only sends (empty text) keep their old immediate display;
        // text sentences go through the kb23 display queue.
        if text.isEmpty {
            bubbles.append(ChatBubble(mine: false, text: text, mediaCode: media))
            saveHistory()
            return
        }
        displayQueue.append(PendingSentence(
            text: text, style: style, seed: seed,
            media: media, shelf: msg["shelf"] as? String))
        pumpDisplay()
    }

    // Shows the next queued sentence when the gate is open: no sentence
    // shown yet, the previous sentence's voice has started, or 0.8 s have
    // passed since it was displayed. Otherwise arms a timer for the rest
    // of the 0.8 s.
    private func pumpDisplay() {
        guard !displayQueue.isEmpty else {
            if pendingDone { pendingDone = false; waiting = false }
            return
        }
        guard let last = lastDisplayedAt else { displayNext(); return }
        if lastPlaybackStarted { displayNext(); return }
        let elapsed = Date().timeIntervalSince(last)
        if elapsed >= 0.8 { displayNext(); return }
        displayTimer?.cancel()
        let token = displayGateToken
        let remaining = UInt64((0.8 - elapsed) * 1_000_000_000)
        displayTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: remaining)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, token == self.displayGateToken else { return }
                self.pumpDisplay()
            }
        }
    }

    private func displayNext() {
        guard !displayQueue.isEmpty else { return }
        let sentence = displayQueue.removeFirst()
        displayTimer?.cancel()
        displayTimer = nil
        displayGateToken += 1
        lastDisplayedAt = Date()
        lastPlaybackStarted = false
        bubbles.append(ChatBubble(mine: false, text: sentence.text, mediaCode: sentence.media))
        saveHistory()
        let index = bubbles.count - 1
        let previous = synthChain
        if let shelf = sentence.shelf, let url = MediaStore.url(for: "shelf-\(shelf)") {
            if bubbles.indices.contains(index) { bubbles[index].audioURL = url; saveHistory() }
            let token = playToken
            synthChain = Task {
                await previous?.value
                guard token == playToken else { return }
                await play(url, signalsDisplay: true)
            }
        } else {
            synthChain = Task {
                await previous?.value
                await speak(text: sentence.text, style: sentence.style, seed: sentence.seed, bubbleIndex: index)
            }
        }
        if displayQueue.isEmpty, pendingDone { pendingDone = false; waiting = false }
        // Arm the 0.8 s fallback for the sentence just shown.
        pumpDisplay()
    }

    // Emotion tags: the worker prefixes the style with [tag]; map it to a
    // concrete delivery caption so her voice shifts per sentence.
    static func applyEmotionTag(_ style: String) -> String {
        let tags: [String: String] = [
            "soft": "やわらかく、近くで囁くように、語尾は静かに落として",
            "bright": "明るく、少し弾む声で、でも落ち着いて",
            "shy": "照れたように小さく、息を混ぜて、語尾は弱く",
            "tease": "少しからかうように、余裕のある低めの声で",
            "breath": "息を多く混ぜて、重く、押し出すように",
            "hot": "興奮を抑えきれないように、息を荒く、密度高く",
            "plead": "おねだりするように、甘く、少し震える声で",
            "after": "余韻の中で、ゆっくり、静かに、息を長く",
        ]
        guard style.hasPrefix("["), let close = style.firstIndex(of: "]") else { return style }
        let tag = String(style[style.index(after: style.startIndex)..<close])
        guard let caption = tags[tag] else { return style }
        let rest = style[style.index(after: close)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? caption : caption + "。" + rest
    }

    private func updateHeat(media: String) {
        if media.hasPrefix("f") { heat = 3 }
        else if media.hasPrefix("e") || media.hasPrefix("act-") { heat = 2 }
        else if media.hasPrefix("c") || media.hasPrefix("d") || media.hasPrefix("morph-") { heat = max(heat == 3 ? 0 : heat, 1) }
    }

    // (No instant ack: shelf clips play only when the reply itself uses one.)

    private func speak(text: String, style: String, seed: UInt32, bubbleIndex: Int) async {
        let token = playToken
        // The engine can throw while the model is still warming up right after
        // the app opens; retry instead of silently dropping the voice.
        if model.ready && !model.warmed { model.preload() }
        for attempt in 0..<4 {
            do {
                let url = try await model.synthesizeChat(text: text, style: style, seed: seed)
                guard token == playToken else { return }
                if bubbles.indices.contains(bubbleIndex) { bubbles[bubbleIndex].audioURL = url; saveHistory() }
                await play(url, signalsDisplay: true)
                return
            } catch {
                if attempt == 3 { return } // keep the text bubble
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard token == playToken else { return }
            }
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

    private func play(_ url: URL, signalsDisplay: Bool = false) async {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if callActive {
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        } else {
            try? session.setCategory(.playback, mode: .spokenAudio)
        }
        try? session.setActive(true)
        #endif
        guard let audio = try? AVAudioPlayer(contentsOf: url) else { return }
        player = audio
        speaking = true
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
            } else if signalsDisplay {
                // kb23: this sentence's voice has started — the next
                // queued sentence may appear now.
                lastPlaybackStarted = true
                pumpDisplay()
            }
        }
        player = nil
        speaking = false
    }
}

private final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    static let shared = PlayerDelegate()
    var onFinish: (() -> Void)?
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish?() }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { onFinish?() }
}

// UITextView-backed composer. SwiftUI's TextField dropped the first kana out of
// IME composition on this screen; UITextView keeps marked text intact.
struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = .preferredFont(forTextStyle: .body)
        tv.textColor = .white
        tv.tintColor = UIColor(red: 0.35, green: 0.85, blue: 0.45, alpha: 1)
        tv.backgroundColor = .clear
        tv.isScrollEnabled = false
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        let ph = UILabel()
        ph.text = "メッセージを入力"
        ph.font = tv.font
        ph.textColor = UIColor(white: 1, alpha: 0.35)
        ph.translatesAutoresizingMaskIntoConstraints = false
        ph.tag = 99
        tv.addSubview(ph)
        NSLayoutConstraint.activate([
            ph.leadingAnchor.constraint(equalTo: tv.leadingAnchor),
            ph.topAnchor.constraint(equalTo: tv.topAnchor, constant: 6),
        ])
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        context.coordinator.parent = self
        // After send, the binding is empty: clear for real even if an IME
        // conversion was still marked, or the sent text stays in the field.
        // Setting tv.text directly does not stick during Japanese IME
        // composition (the marked text returns); replace() over the whole
        // range goes through the input system and ends composition.
        if text.isEmpty && !tv.text.isEmpty {
            if let range = tv.textRange(from: tv.beginningOfDocument, to: tv.endOfDocument) {
                tv.replace(range, withText: "")
            } else {
                tv.unmarkText()
                tv.text = ""
            }
        } else if tv.markedTextRange == nil && tv.text != text {
            tv.text = text
        }
        tv.viewWithTag(99)?.isHidden = !tv.text.isEmpty
        if focused && !tv.isFirstResponder {
            DispatchQueue.main.async { tv.becomeFirstResponder() }
        } else if !focused && tv.isFirstResponder {
            DispatchQueue.main.async { tv.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView tv: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 200
        let fit = tv.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: min(max(fit.height, 34), 110))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextView
        init(_ parent: ComposerTextView) { self.parent = parent }
        func textViewDidChange(_ tv: UITextView) {
            parent.text = tv.text
            tv.viewWithTag(99)?.isHidden = !tv.text.isEmpty
        }
        func textViewDidBeginEditing(_ tv: UITextView) { parent.focused = true }
        func textViewDidEndEditing(_ tv: UITextView) { parent.focused = false }
    }
}

struct ChatView: View {
    @AppStorage("backchannelsEnabled") private var backchannelsEnabled = true
    @AppStorage("haasEnabled") private var haasEnabled = true
    @ObservedObject private var haas = HaasASR.shared
    @ObservedObject var model: TrialViewModel
    @StateObject private var chat: ChatModel
    @State private var showingKey = false
    @State private var inputExpanded = true
    @State private var inputFocused: Bool = false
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
                // (kb18) duplicate scroll triggers removed: three scrollTo
                // calls per new bubble caused overlapping-layout glitches
                // mid-animation. The single bubbles.count handler above
                // plus inputFocused cover new content and keyboard open.
            }
            // Interactive dismissal also fired on programmatic scrolls after
            // send, folding the keyboard; tap-outside below handles folding.
            .scrollDismissesKeyboard(.never)
            .simultaneousGesture(TapGesture().onEnded {
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            HStack(spacing: 8) {
                ComposerTextView(text: $chat.input, focused: $inputFocused)
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .background(Color.lineOther)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                Button {
                    chat.send()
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
                    HStack(spacing: 18) {
                        Button { chat.callActive = true } label: {
                            Image(systemName: "phone.fill").foregroundStyle(Color.white)
                        }
                        Image(systemName: "gearshape").foregroundStyle(Color.white)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $chat.callActive) {
            CallView(chat: chat)
        }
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
                    Section("通話") {
                        Toggle("相槌", isOn: $backchannelsEnabled)
                        Text("通話中、話の切れ目で小さく相槌を打つ。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Toggle("Haas聞き取り", isOn: $haasEnabled)
                        switch haas.state {
                        case .absent:
                            Button("Haasモデルをダウンロード（約666MB）") { haas.download() }
                            Text("通話の聞き取り精度が上がります。Wi-Fiでのダウンロードがおすすめです。入れるまでは今の聞き取りのままです。")
                                .font(.footnote).foregroundStyle(.secondary)
                        case .downloading(let p):
                            ProgressView(value: p) { Text("ダウンロード中… \(Int(p * 100))%") }
                        case .loading:
                            Text("Haasモデルを読み込み中…")
                                .font(.footnote).foregroundStyle(.secondary)
                        case .ready:
                            Text("Haasモデル準備完了。通話で使われます。")
                                .font(.footnote).foregroundStyle(.secondary)
                        case .failed(let msg):
                            Button("Haasモデルをダウンロード（約666MB）") { haas.download() }
                            Text(msg)
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section("版") {
                        Text("kb23（まとめ送り対応）")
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
                    .contextMenu {
                        Button { UIPasteboard.general.string = bubble.text } label: { Label("コピー", systemImage: "doc.on.doc") }
                    }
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

// MARK: - Call mode (LINE-style: phone button top-right of chat)

// Smart Turn v3.2 (CoreML): probability that the user's turn is complete,
// from the last 8 s of 16 kHz audio. Replaces the fixed 1.0 s silence rule
// in call mode: real endpoints finish in ~0.25 s, mid-sentence pauses keep
// listening. Falls back to the silence rule when the model is absent.
final class SmartTurnModel {
    private let model: MLModel?
    init() {
        if let url = Bundle.main.url(forResource: "smart_turn", withExtension: "mlmodelc") {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            model = try? MLModel(contentsOf: url, configuration: config)
        } else {
            model = nil
        }
    }
    var available: Bool { model != nil }
    func probability(samples16k: [Float]) -> Float? {
        guard let model else { return nil }
        guard let window = try? MLMultiArray(shape: [1, 128000], dataType: .float32) else { return nil }
        let tail = samples16k.suffix(128000)
        let offset = 128000 - tail.count
        let ptr = window.dataPointer.bindMemory(to: Float.self, capacity: 128000)
        for i in 0..<128000 { ptr[i] = 0 }
        for (i, v) in tail.enumerated() { ptr[offset + i] = v }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["audio": window]),
              let out = try? model.prediction(from: provider),
              let prob = out.featureValue(for: "probability")?.multiArrayValue else { return nil }
        return prob[0].floatValue
    }
}

final class SpeechListener: ObservableObject {
    @Published var partial = ""
    @Published var listening = false
    var onFinal: ((String) -> Void)?
    // While she speaks, drop mic buffers so her voice never reaches the
    // recognizer even in the gap before the engine stops.
    var shouldAccept: () -> Bool = { true }
    var backchannelsEnabled = true
    var haasEnabled = true

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var lastPartial = ""

    // kb19: turn endpointing + backchannels.
    private let smartTurn = SmartTurnModel()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var turnSamples: [Float] = []
    private var speechSeen = false
    private var speechSeconds: Double = 0
    private var lastSpeechAt = Date()
    private var checkTimer: Timer?
    private var turnCheckInFlight = false
    private var backchannelPlayer: AVAudioPlayer?
    private var lastBackchannelAt = Date.distantPast
    private var backchannelThisPause = false
    private var backchannelIndex = 0
    private let turnQueue = DispatchQueue(label: "smartturn", qos: .userInitiated)

    // kb22: Haas streaming ASR (falls back to Apple Speech when unavailable).
    private var usingHaas = false
    private var haasSession: StreamSession?
    private var haasPending: [Float] = []
    private var haasStepping = false
    private var finishing = false

    func start() {
        guard !listening else { return }
        if haasEnabled && HaasASR.shared.ready {
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                guard granted else { return }
                DispatchQueue.main.async { self?.begin() }
            }
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard status == .authorized else { return }
            DispatchQueue.main.async { self?.begin() }
        }
    }

    private func begin() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer?.supportsOnDeviceRecognition == true { req.requiresOnDeviceRecognition = true }
        request = req
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        if let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) {
            targetFormat = target
            converter = AVAudioConverter(from: format, to: target)
        }
        turnSamples = []
        speechSeen = false
        speechSeconds = 0
        lastSpeechAt = Date()
        backchannelThisPause = false
        finishing = false
        usingHaas = haasEnabled && HaasASR.shared.ready
        haasSession = usingHaas ? HaasASR.shared.makeSession() : nil
        if usingHaas && haasSession == nil { usingHaas = false }
        haasPending = []
        haasStepping = false
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, self.shouldAccept() else { return }
            if !self.usingHaas { self.request?.append(buffer) }
            self.ingest(buffer)
        }
        startCheckTimer()
        engine.prepare()
        try? engine.start()
        listening = true
        partial = ""
        lastPartial = ""
        guard !usingHaas else { return }
        task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                DispatchQueue.main.async {
                    self.partial = text
                    if text != self.lastPartial {
                        self.lastPartial = text
                        self.armSilenceTimer()
                    }
                    if result.isFinal { self.finish() }
                }
            }
            if error != nil { DispatchQueue.main.async { self.finish() } }
        }
    }

    private func armSilenceTimer() {
        // Fallback only (Smart Turn model absent): the pre-kb19 1.0 s rule.
        guard !smartTurn.available else { return }
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            self?.finish()
        }
    }

    private func ingest(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let target = targetFormat else { return }
        let ratio = 16000.0 / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, outStatus in
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let ch = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        guard n > 0 else { return }
        let samples = Array(UnsafeBufferPointer(start: ch, count: n))
        var sum: Float = 0
        for v in samples { sum += v * v }
        let rms = sqrt(sum / Float(n))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.turnSamples.append(contentsOf: samples)
            if self.turnSamples.count > 160000 {
                self.turnSamples.removeFirst(self.turnSamples.count - 160000)
            }
            if rms > 0.015 {
                self.speechSeen = true
                self.speechSeconds += Double(n) / 16000.0
                self.lastSpeechAt = Date()
                self.backchannelThisPause = false
            }
            if self.usingHaas {
                self.haasPending.append(contentsOf: samples)
                self.pumpHaas()
            }
        }
    }

    private func pumpHaas() {
        guard usingHaas, let session = haasSession, !haasStepping else { return }
        if !haasPending.isEmpty {
            try? session.push(haasPending)
            haasPending = []
        }
        guard session.ready else { return }
        haasStepping = true
        Task { [weak self] in
            _ = try? await session.step()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.haasStepping = false
                if self.usingHaas, self.haasSession === session {
                    self.partial = session.text
                }
                self.pumpHaas()
            }
        }
    }

    private func startCheckTimer() {
        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.checkEndpoint()
        }
    }

    private func checkEndpoint() {
        guard listening, speechSeen, !turnCheckInFlight else { return }
        let silence = Date().timeIntervalSince(lastSpeechAt)
        guard silence >= 0.25 else { return }
        if !smartTurn.available {
            if silence >= 1.0 { finish() } else { maybeBackchannel(silence: silence, complete: false) }
            return
        }
        turnCheckInFlight = true
        let samples = turnSamples
        turnQueue.async { [weak self] in
            let prob = self?.smartTurn.probability(samples16k: samples)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.turnCheckInFlight = false
                guard self.listening, self.speechSeen else { return }
                let silenceNow = Date().timeIntervalSince(self.lastSpeechAt)
                guard silenceNow >= 0.25 else { return }
                if let prob, prob > 0.5 {
                    self.finish()
                } else if silenceNow >= 2.5 {
                    self.finish()
                } else {
                    self.maybeBackchannel(silence: silenceNow, complete: false)
                }
            }
        }
    }

    private func maybeBackchannel(silence: Double, complete: Bool) {
        guard backchannelsEnabled, !complete else { return }
        guard speechSeconds >= 3.0, silence >= 0.3, silence <= 0.9 else { return }
        guard !backchannelThisPause else { return }
        guard Date().timeIntervalSince(lastBackchannelAt) >= 4.0 else { return }
        let text = partial
        let questionish = text.hasSuffix("？") || text.hasSuffix("?") || text.hasSuffix("かな")
            || text.hasSuffix("だよね") || text.hasSuffix("でしょ")
        let pool = questionish ? ["bc-hee", "bc-honto"] : ["bc-un", "bc-unun", "bc-sokka", "bc-hee"]
        let clip = pool[backchannelIndex % pool.count]
        backchannelIndex += 1
        guard let url = MediaStore.url(for: "shelf-\(clip)") else { return }
        backchannelThisPause = true
        lastBackchannelAt = Date()
        let player = try? AVAudioPlayer(contentsOf: url)
        player?.volume = 0.35
        player?.play()
        backchannelPlayer = player
    }

    private func finish() {
        if usingHaas, let session = haasSession {
            guard !finishing else { return }
            finishing = true
            let pending = haasPending
            let partialSnapshot = partial
            stop()
            Task { [weak self] in
                if !pending.isEmpty { try? session.push(pending) }
                let flushed = (try? await session.flush()) ?? ""
                let text = (flushed.isEmpty ? partialSnapshot : flushed)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    if !text.isEmpty { self?.onFinal?(text) }
                }
            }
            return
        }
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        stop()
        if !text.isEmpty { onFinal?(text) }
    }

    func stop() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        checkTimer?.invalidate()
        checkTimer = nil
        backchannelPlayer?.stop()
        backchannelPlayer = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        haasSession = nil
        haasPending = []
        haasStepping = false
        listening = false
    }
}

struct CallView: View {
    @ObservedObject var chat: ChatModel
    @AppStorage("backchannelsEnabled") private var backchannelsEnabled = true
    @AppStorage("haasEnabled") private var haasEnabled = true
    @StateObject private var listener = SpeechListener()
    @State private var muted = false
    @State private var seconds = 0
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var statusText: String {
        if muted { return "ミュート中" }
        if chat.speaking { return "詩織が話してる" }
        if chat.waiting { return "考えてる…" }
        return "聞いてるよ"
    }
    private var lastHerLine: String {
        chat.bubbles.last(where: { !$0.mine && !$0.text.isEmpty })?.text ?? ""
    }
    private var lastMedia: String? {
        chat.bubbles.last(where: { $0.mediaCode != nil })?.mediaCode
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Spacer()
                if let code = lastMedia, let url = MediaStore.url(for: code) {
                    if url.pathExtension.lowercased() == "mp4" || url.pathExtension.lowercased() == "mov" {
                        LoopingVideoView(url: url)
                            .frame(width: 260, height: 346)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                    } else if let img = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: img).resizable().scaledToFill()
                            .frame(width: 260, height: 346)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                } else if let avatarURL = MediaStore.url(for: "avatar"),
                          let img = UIImage(contentsOfFile: avatarURL.path) {
                    Image(uiImage: img).resizable().scaledToFill()
                        .frame(width: 180, height: 180)
                        .clipShape(Circle())
                }
                Text("詩織").font(.system(size: 22, weight: .semibold)).foregroundStyle(.white)
                Text(statusText).font(.system(size: 14)).foregroundStyle(.white.opacity(0.75))
                Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.5))
                if !listener.partial.isEmpty {
                    Text(listener.partial).font(.system(size: 15)).foregroundStyle(Color.lineGreen)
                        .multilineTextAlignment(.center).padding(.horizontal, 24)
                }
                if !lastHerLine.isEmpty {
                    Text(lastHerLine).font(.system(size: 16)).foregroundStyle(.white)
                        .multilineTextAlignment(.center).padding(.horizontal, 24)
                }
                Spacer()
                if chat.speaking {
                    Button { chat.interruptPlayback() } label: {
                        Text("止める").font(.subheadline.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 18).padding(.vertical, 9)
                            .background(Capsule().fill(Color.white.opacity(0.18)))
                    }
                    .padding(.bottom, 14)
                }
                HStack(spacing: 44) {
                    Button {
                        muted.toggle()
                        if muted { listener.stop() } else { listener.start() }
                    } label: {
                        Image(systemName: muted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 22)).foregroundStyle(.white)
                            .frame(width: 62, height: 62)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                    Button {
                        listener.stop()
                        chat.callActive = false
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 24)).foregroundStyle(.white)
                            .frame(width: 70, height: 70)
                            .background(Circle().fill(Color.red))
                    }
                }
                .padding(.bottom, 36)
            }
        }
        .onAppear {
            listener.onFinal = { text in chat.sendCall(text) }
            listener.shouldAccept = { !chat.speaking }
            listener.start()
        }
        .onDisappear { listener.stop() }
        .onReceive(ticker) { _ in seconds += 1 }
        .onAppear {
            listener.backchannelsEnabled = backchannelsEnabled
            listener.haasEnabled = haasEnabled
            HaasASR.shared.loadIfPresent()
        }
        .onChange(of: backchannelsEnabled) { _, v in listener.backchannelsEnabled = v }
        .onChange(of: haasEnabled) { _, v in listener.haasEnabled = v }
        .onChange(of: chat.speaking) { _, speaking in
            // Pause the mic while she speaks so her voice is not transcribed;
            // resume listening when she finishes. (No barge-in, per user.)
            if speaking { listener.stop() }
            else if !muted && chat.callActive { listener.start() }
        }
    }
}
