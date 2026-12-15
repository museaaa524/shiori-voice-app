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

final class RelayClient {
    static let host = "ntfy.envs.net"
    let crypto: RelayCrypto

    init(crypto: RelayCrypto) { self.crypto = crypto }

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

    // Polls the down topic for decrypted messages until cancelled.
    // (SSE streaming proved unreliable on device; short polling with
    // ntfy's since cursor is simple and catches up after gaps.)
    func streamDown(onMessage: @escaping ([String: Any]) -> Void) async {
        var since = String(Int(Date().timeIntervalSince1970) - 300)
        var seen = Set<String>()
        while !Task.isCancelled {
            let urlString = "https://\(Self.host)/\(crypto.topic("down"))/json?poll=1&since=\(since)"
            if let url = URL(string: urlString),
               let (data, _) = try? await URLSession.shared.data(from: url),
               let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    guard let lineData = line.data(using: .utf8),
                          let ev = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          ev["event"] as? String == "message",
                          let id = ev["id"] as? String,
                          !seen.contains(id),
                          let body = ev["message"] as? String,
                          let msg = crypto.decrypt(body) else { continue }
                    seen.insert(id)
                    since = id
                    onMessage(msg)
                }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
    }
}
