import Foundation
import CryptoKit

// Encrypted relay transport over a public ntfy instance.
// Payloads are AES-256-GCM encrypted with a pairing key the user pastes once;
// the relay only ever sees ciphertext and unguessable topic names.
struct RelayCrypto {
    let key: SymmetricKey

    init?(base64: String) {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed), data.count == 32 else { return nil }
        key = SymmetricKey(data: data)
    }

    func topic(_ name: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key)
        let hex = mac.map { String(format: "%02x", $0) }.joined()
        return "shiori-" + String(hex.prefix(32))
    }

    func encrypt(_ object: [String: Any]) -> String? {
        guard let plain = try? JSONSerialization.data(withJSONObject: object),
              let sealed = try? AES.GCM.seal(plain, using: key),
              let combined = sealed.combined else { return nil }
        return combined.base64EncodedString()
    }

    func decrypt(_ base64: String) -> [String: Any]? {
        guard let data = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key),
              let obj = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else { return nil }
        return obj
    }
}

// Down-stream: SSE push via URLSessionDataDelegate (delivers as messages
// arrive), with a slow poll as backstop. Both paths dedupe by message id.
final class RelayClient: NSObject, URLSessionDataDelegate {
    static let host = "ntfy.envs.net"
    let crypto: RelayCrypto

    private var onMessage: (([String: Any]) -> Void)?
    private var seen = Set<String>()
    private var since = String(Int(Date().timeIntervalSince1970) - 300)
    private let lock = NSLock()
    private var buffer = Data()
    private var sseTask: URLSessionDataTask?
    private var session: URLSession?
    private var stopped = false

    init(crypto: RelayCrypto) {
        self.crypto = crypto
        super.init()
    }

    func postUp(_ object: [String: Any]) async {
        guard let body = crypto.encrypt(object),
              let url = URL(string: "https://\(Self.host)/\(crypto.topic("up"))") else { return }
        // Retry until the relay accepts it (rate limits / transient drops
        // must not silently lose the user's message).
        for attempt in 0..<12 {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = Data(body.utf8)
            req.timeoutInterval = 10
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                return
            }
            let wait = min(8.0, 0.5 * pow(2.0, Double(attempt)))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    func streamDown(onMessage: @escaping ([String: Any]) -> Void) async {
        self.onMessage = onMessage
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 86400
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        startSSE()
        // Backstop poll: catches anything SSE missed (reconnect gaps).
        while !Task.isCancelled {
            await pollOnce()
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
        stopped = true
        sseTask?.cancel()
        session?.invalidateAndCancel()
    }

    private func startSSE() {
        guard !stopped, let session,
              let url = URL(string: "https://\(Self.host)/\(crypto.topic("down"))/sse") else { return }
        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        sseTask = session.dataTask(with: req)
        sseTask?.resume()
    }

    private func handleEventLine(_ line: String) {
        guard line.hasPrefix("data:") else { return }
        let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let data = json.data(using: .utf8),
              let ev = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        deliver(ev)
    }

    private func deliver(_ ev: [String: Any]) {
        guard ev["event"] as? String == "message",
              let id = ev["id"] as? String,
              let body = ev["message"] as? String,
              let msg = crypto.decrypt(body) else { return }
        lock.lock()
        let fresh = !seen.contains(id)
        if fresh { seen.insert(id); since = id }
        lock.unlock()
        if fresh { onMessage?(msg) }
    }

    private func pollOnce() async {
        lock.lock(); let cursor = since; lock.unlock()
        let urlString = "https://\(Self.host)/\(crypto.topic("down"))/json?poll=1&since=\(cursor)"
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let text = String(data: data, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            guard let lineData = line.data(using: .utf8),
                  let ev = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
            deliver(ev)
        }
    }

    // MARK: URLSessionDataDelegate (SSE)
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<nl]
            if let line = String(data: Data(lineData), encoding: .utf8) { lines.append(line) }
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines { handleEventLine(line) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !stopped else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.startSSE()
        }
    }
}
