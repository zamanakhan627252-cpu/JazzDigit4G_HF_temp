import Foundation

struct DiagnosticsPayload: Codable {
    let schema: Int
    let event: String
    let generatedAt: String
    let app: String
    let build: String
    let bundle: String
    let ios: String
    let device: String
    let vendorId: String
    let callUI: String
    let bleState: String
    let attested: Bool
    let connectedName: String?
    let callState: String
    let audioRoute: String
    let audioError: String?
    let hfpPaired: Bool
    let routeReport: String
    let lastError: String?
    let callKit: String?
    let probes: [String]
    let logLines: [String]
}

/// Uploads diagnostics to the PhoneRelay log server. Payloads are first written
/// to `Documents/upload-queue`, so a failed upload (PC off, wrong Wi-Fi, app
/// killed) is retried on the next launch/foreground instead of being lost.
final class DiagnosticsUploader {
    var onLog: ((String) -> Void)?

    private let session: URLSession
    private let queueDirectory: URL
    private let work = DispatchQueue(label: "com.labnexus.phonerelay.upload")

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["User-Agent": "PhoneRelay-iOS"]
        session = URLSession(configuration: configuration)

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        queueDirectory = documents.appendingPathComponent("upload-queue", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: queueDirectory,
            withIntermediateDirectories: true
        )
    }

    var queuedCount: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: queueDirectory.path).count) ?? 0
    }

    func upload(
        _ payload: DiagnosticsPayload,
        endpoint: String,
        completion: ((String) -> Void)? = nil
    ) {
        guard let url = URL(string: endpoint), url.scheme != nil, url.host != nil else {
            completion?("invalid endpoint \(endpoint)")
            return
        }
        work.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(payload) else {
                completion?("could not encode payload")
                return
            }
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let file = self.queueDirectory.appendingPathComponent("\(stamp)-\(payload.event).json")
            try? data.write(to: file)

            let outcome = self.flushLocked(url: url)
            completion?(outcome)
        }
    }

    func flush(endpoint: String, completion: ((String) -> Void)? = nil) {
        guard let url = URL(string: endpoint), url.scheme != nil, url.host != nil else {
            completion?("invalid endpoint \(endpoint)")
            return
        }
        work.async {
            completion?(self.flushLocked(url: url))
        }
    }

    private func flushLocked(url: URL) -> String {
        let all = (try? FileManager.default.contentsOfDirectory(
            at: queueDirectory,
            includingPropertiesForKeys: [.creationDateKey]
        )) ?? []

        // Old queued payloads were blocking fresh ones: the backlog was sent
        // oldest-first, so today's session arrived last. Drop anything older
        // than 6 hours and send newest-first.
        let cutoff = Date().addingTimeInterval(-6 * 3600)
        var files: [URL] = []
        for file in all {
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate)
                ?? Date.distantPast
            if created < cutoff {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            files.append(file)
        }
        files.sort { $0.lastPathComponent > $1.lastPathComponent }

        guard !files.isEmpty else { return "nothing queued" }

        var sent = 0
        var lastId = "-"
        var failure: String?

        for file in files.prefix(30) {
            switch post(file: file, to: url) {
            case .success(let id):
                sent += 1
                lastId = id
                try? FileManager.default.removeItem(at: file)
            case .failure(let message):
                failure = message
            }
            if failure != nil { break }
        }

        if let failure {
            return "queued (sent \(sent)): \(failure)"
        }
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: queueDirectory.path).count) ?? 0
        let tail = remaining > 0 ? ", \(remaining) still queued" : ""
        return "uploaded \(sent), id \(lastId)\(tail)"
    }

    private enum UploadOutcome {
        case success(String)
        case failure(String)
    }

    private func post(file: URL, to url: URL) -> UploadOutcome {
        guard let data = try? Data(contentsOf: file) else {
            return .failure("queue file unreadable")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data

        let semaphore = DispatchSemaphore(value: 0)
        var outcome: UploadOutcome = .failure("no response")

        let task = session.dataTask(with: request) { body, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome = .failure(error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                outcome = .failure("no HTTP response")
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                let text = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                outcome = .failure("HTTP \(http.statusCode) \(text.prefix(120))")
                return
            }
            if let body,
               let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let id = object["id"] {
                outcome = .success("\(id)")
            } else {
                outcome = .success("ok")
            }
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 15)
        return outcome
    }
}
