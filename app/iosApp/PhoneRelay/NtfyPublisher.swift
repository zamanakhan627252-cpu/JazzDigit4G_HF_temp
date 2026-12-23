import Foundation

/// Publishes diagnostics over HTTPS so the phone never needs to be on the same
/// Wi-Fi as the PC. Uses a public ntfy topic: no account, no key, readable with
/// `GET https://ntfy.sh/<topic>/json?poll=1&since=24h`.
///
/// Payloads larger than one ntfy message are split into
/// `PRD|<session>|<i>/<n>|<chunk>` pieces preceded by a `PRS|` summary line, so
/// the parts can be reassembled in order.
final class NtfyPublisher {
    var onLog: ((String) -> Void)?

    private let topic: String
    private let session: URLSession
    private let work = DispatchQueue(label: "com.labnexus.phonerelay.ntfy")

    init(topic: String) {
        self.topic = topic
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        configuration.httpAdditionalHeaders = ["User-Agent": "PhoneRelay-iOS"]
        session = URLSession(configuration: configuration)
    }

    func publish(_ payload: DiagnosticsPayload, completion: ((String) -> Void)? = nil) {
        work.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            guard let data = try? encoder.encode(payload),
                  let text = String(data: data, encoding: .utf8) else {
                completion?("encode failed")
                return
            }

            let sessionId = String(UUID().uuidString.prefix(8)).lowercased()
            let summary = "PRS|\(sessionId)|\(payload.event)"
                + "|app=\(payload.app)(\(payload.build))"
                + "|ios=\(payload.ios)"
                + "|call=\(payload.callState)"
                + "|ble=\(payload.bleState)"
                + "|hfp=\(payload.hfpPaired)"
                + "|err=\(payload.audioError ?? "-")"

            var delivered = self.post(summary, title: "PR \(payload.event) summary")
            let chunks = Self.chunk(text, size: 3200)
            for (index, chunk) in chunks.enumerated() {
                let body = "PRD|\(sessionId)|\(index + 1)/\(chunks.count)|\(chunk)"
                if !self.post(body, title: "PR \(payload.event) \(index + 1)/\(chunks.count)") {
                    delivered = false
                    break
                }
            }
            completion?(
                delivered
                    ? "ntfy \(sessionId) \(chunks.count) part(s)"
                    : "ntfy \(sessionId) upload failed"
            )
        }
    }

    private func post(_ body: String, title: String) -> Bool {
        guard let url = URL(string: "https://ntfy.sh/\(topic)") else { return false }
        for attempt in 0..<2 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(title, forHTTPHeaderField: "Title")
            request.setValue("phone", forHTTPHeaderField: "Tags")
            request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)

            let semaphore = DispatchSemaphore(value: 0)
            var ok = false
            let task = session.dataTask(with: request) { _, response, _ in
                if let http = response as? HTTPURLResponse {
                    ok = (200..<300).contains(http.statusCode)
                }
                semaphore.signal()
            }
            task.resume()
            _ = semaphore.wait(timeout: .now() + 12)
            if ok { return true }
            // ntfy rate-limits bursts; one retry after a pause keeps a payload
            // complete instead of abandoning it halfway.
            if attempt == 0 { Thread.sleep(forTimeInterval: 2.0) }
        }
        return false
    }

    static func chunk(_ text: String, size: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        var bytes = 0
        for character in text {
            let count = String(character).utf8.count
            if bytes + count > size, !current.isEmpty {
                chunks.append(current)
                current = ""
                bytes = 0
            }
            current.append(character)
            bytes += count
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks.isEmpty ? [""] : chunks
    }
}
