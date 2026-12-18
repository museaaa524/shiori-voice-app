import Foundation

// kb22: Haas-ja-v1.5 on-device ASR for call mode.
// The model (~666 MB) is downloaded from Hugging Face on demand into
// Documents/HaasModel; until it is present and loaded, call mode keeps
// using Apple Speech. Sources of HaasCoreML are vendored under
// HaasCoreML/ (Apache-2.0, third-intelligence/Haas-ASR).
final class HaasASR: ObservableObject {
    static let shared = HaasASR()

    enum State: Equatable {
        case absent
        case downloading(Double)
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .absent

    private var transcriber: HaasTranscriber?
    private var downloadTask: Task<Void, Never>?

    private static let base = "https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML/resolve/main/Haas-ja-v1.5-int8"
    // Relative path -> byte size (speaker.mlpackage omitted: focus mode unused).
    private static let files: [(String, Int64)] = [
        ("config.json", 916),
        ("decoder.bin", 25_019_004),
        ("encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel", 4_522_092),
        ("encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin", 635_690_510),
        ("encoder.mlpackage/Manifest.json", 617),
        ("mel_filterbank.f32", 131_584),
        ("mel_window.f32", 1_600),
        ("tokenizer.json", 405_686),
        ("vocab.json", 23_661),
    ]
    private static var totalBytes: Int64 { files.reduce(0) { $0 + $1.1 } }

    var modelDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HaasModel", isDirectory: true)
    }

    var modelPresent: Bool {
        FileManager.default.fileExists(atPath: modelDir.appendingPathComponent("config.json").path)
    }

    var ready: Bool { state == .ready && transcriber != nil }

    private init() {
        if modelPresent { state = .loading; load() }
    }

    func loadIfPresent() {
        guard modelPresent, transcriber == nil else { return }
        state = .loading
        load()
    }

    private func load() {
        let dir = modelDir
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let t = try await HaasTranscriber.load(directory: dir, computeUnits: .cpuAndNeuralEngine)
                try await t.prepare(streaming: true)
                await MainActor.run {
                    self?.transcriber = t
                    self?.state = .ready
                }
            } catch {
                await MainActor.run { self?.state = .failed("読み込みに失敗しました") }
            }
        }
    }

    func makeSession() -> StreamSession? {
        guard let transcriber else { return nil }
        let vocab = try? Vocabulary([(written: "詩織", readings: ["しおり"])])
        return try? transcriber.makeStreamSession(mode: "intended", vocabulary: vocab)
    }

    func download() {
        guard downloadTask == nil else { return }
        state = .downloading(0)
        let dir = modelDir
        downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            var done: Int64 = 0
            do {
                for (rel, size) in Self.files {
                    let dest = dir.appendingPathComponent(rel)
                    if fm.fileExists(atPath: dest.path) {
                        done += size
                        await MainActor.run { self?.state = .downloading(Double(done) / Double(Self.totalBytes)) }
                        continue
                    }
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let url = URL(string: "\(Self.base)/\(rel)")!
                    let (tmp, _) = try await URLSession.shared.download(from: url)
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.moveItem(at: tmp, to: dest)
                    done += size
                    await MainActor.run { self?.state = .downloading(Double(done) / Double(Self.totalBytes)) }
                }
                await MainActor.run {
                    self?.downloadTask = nil
                    self?.state = .loading
                    self?.load()
                }
            } catch {
                await MainActor.run {
                    self?.downloadTask = nil
                    self?.state = .failed("ダウンロードに失敗しました。通信を確認してもう一度どうぞ")
                }
            }
        }
    }
}
