import Foundation
import CryptoKit
import Security

/// One LAN SIM phone that answered the discovery broadcast.
struct LanSmsPeer: Identifiable, Hashable {
    let host: String
    let name: String
    let controlPort: UInt16

    var id: String { host }
}

/// Finds LAN SIM phones on the local network.
///
/// A04's PhoneRelay dialer answers a UDP broadcast on 47603 with
/// `LANSIM <tcpPort> <audioPort> <name>`. Blocks for up to `timeout` seconds,
/// so call it off the main thread.
enum LanSmsDiscovery {
    static let port: UInt16 = 47603

    static func scan(timeout: TimeInterval = 1.6) -> [LanSmsPeer] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let probe = Array("LANSIM?".utf8)
        for target in broadcastAddresses() {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = target
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    probe.withUnsafeBytes { raw in
                        sendto(fd, raw.baseAddress, probe.count, 0, sa,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        var found: [String: LanSmsPeer] = [:]
        var buffer = [UInt8](repeating: 0, count: 512)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, &buffer, buffer.count, 0, sa, &fromLen)
                }
            }
            guard n > 0 else { continue }

            let text = String(decoding: buffer[0..<n], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix("LANSIM") else { continue }
            let parts = text.split(separator: " ")
            let tcp = UInt16(parts.count > 1 ? String(parts[1]) : "") ?? 47600
            let name = parts.count > 3 ? parts[3...].joined(separator: " ") : "SIM phone"

            var raw = from.sin_addr
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &raw, &host, socklen_t(host.count)) != nil else { continue }
            let address = String(cString: host)
            found[address] = LanSmsPeer(host: address, name: name, controlPort: tcp)
        }
        return Array(found.values)
    }

    private static func broadcastAddresses() -> [in_addr] {
        var list: [in_addr] = [in_addr(s_addr: INADDR_BROADCAST)]
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return list }
        defer { freeifaddrs(ifaddr) }

        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, (flags & IFF_BROADCAST) != 0,
               let sa = ptr.pointee.ifa_dstaddr {
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr
                }
                if addr.s_addr != 0, !list.contains(where: { $0.s_addr == addr.s_addr }) {
                    list.append(addr)
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return list
    }
}

/// Minimal LAN control client for the SMS companion (A04 PhoneRelay dialer).
///
/// Speaks the same line protocol as PhoneRelay's LanSimClient: optional HMAC
/// challenge, `PING`/`PONG`, and `SMS <command>` / `SMS {json}` frames. Callbacks
/// run on the main thread.
final class LanSmsClient {
    var onState: ((_ connected: Bool, _ attested: Bool, _ status: String) -> Void)?
    var onLine: ((String) -> Void)?

    private(set) var isConnected = false
    private(set) var isAttested = false
    private(set) var status = "disconnected"

    var host = ""
    var token = ""

    private let lock = NSLock()
    private let controlQueue = DispatchQueue(label: "digitmessages.lan.control")
    private let writeQueue = DispatchQueue(label: "digitmessages.lan.write")
    private let heartbeatQueue = DispatchQueue(label: "digitmessages.lan.heartbeat")
    private var fd: Int32 = -1
    private var running = false
    private var generation = 0
    private var heartbeat: DispatchSourceTimer?
    private var chalClientNonce: String?
    private var helloPending = false
    private var legacyOpen = false

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        let target = host.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        guard !target.isEmpty else {
            publish(false, false, "no SIM phone address")
            return
        }
        launch(target)
    }

    func connect(host: String, token: String = "") {
        lock.lock()
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        running = true
        lock.unlock()
        launch(self.host)
    }

    func stop() {
        lock.lock()
        running = false
        generation += 1
        lock.unlock()
        closeSocket()
        heartbeat?.cancel()
        heartbeat = nil
        publish(false, false, "disconnected")
    }

    func disconnect() {
        lock.lock()
        running = false
        generation += 1
        lock.unlock()
        closeSocket()
        heartbeat?.cancel()
        heartbeat = nil
        publish(false, false, "disconnected")
    }

    @discardableResult
    func sendLine(_ line: String) -> Bool {
        guard let data = (line + "\n").data(using: .utf8) else { return false }
        var ok = false
        lock.lock()
        let current = fd
        lock.unlock()
        guard current >= 0 else { return false }
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.fd >= 0 else { return }
            data.withUnsafeBytes { self.writeAll(self.fd, $0.baseAddress, data.count) }
        }
        lock.lock()
        ok = fd >= 0
        lock.unlock()
        return ok
    }

    // MARK: - session

    private func launch(_ target: String) {
        lock.lock()
        generation += 1
        let gen = generation
        lock.unlock()
        closeSocket()
        heartbeat?.cancel()
        heartbeat = nil
        controlQueue.async { [weak self] in
            self?.runSession(gen: gen, target: target)
        }
    }

    private func runSession(gen: Int, target: String) {
        while isCurrent(gen) {
            let socketFD = Self.openSocket(host: target, port: 47600)
            if socketFD < 0 {
                publish(false, false, "connect failed")
                if isCurrent(gen) { usleep(1_500_000) }
                continue
            }
            lock.lock()
            fd = socketFD
            tokenLocal = token
            lock.unlock()
            publish(false, false, "connecting")
            chalClientNonce = nil
            helloPending = false
            legacyOpen = false

            if tokenLocal.isEmpty {
                sendRaw("HELLO")
                markConnected()
            } else {
                let nonce = Self.makeNonce()
                chalClientNonce = nonce
                helloPending = true
                sendRaw("CHAL \(nonce)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                    guard let self, self.helloPending else { return }
                    self.closeSocket()
                }
            }

            var buffer = [UInt8](repeating: 0, count: 1024)
            var pending = Data()
            while isCurrent(gen) {
                let n = recv(socketFD, &buffer, buffer.count, 0)
                if n <= 0 { break }
                pending.append(contentsOf: buffer[0..<n])
                while let idx = pending.firstIndex(of: 0x0A) {
                    let lineData = pending[..<idx]
                    pending.removeSubrange(...idx)
                    let line = String(decoding: lineData, as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    if !line.isEmpty { handle(line) }
                }
            }
            closeSocket()
            heartbeat?.cancel()
            heartbeat = nil
            publish(false, false, "disconnected")
            if isCurrent(gen) { usleep(2_000_000) }
        }
    }

    private var tokenLocal = ""

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && generation == gen
    }

    private func handle(_ line: String) {
        if line == "PONG" {
            return
        } else if line.hasPrefix("CHALR ") {
            let parts = line.split(separator: " ")
            guard parts.count >= 3, let client = chalClientNonce else {
                closeSocket()
                return
            }
            let server = String(parts[1])
            let proof = String(parts[2]).lowercased()
            let expected = Self.hmacHex(tokenLocal, "pr-srv-v1|" + client + "|" + server)
            guard let expected, expected == proof else {
                publish(false, false, "auth failed")
                closeSocket()
                return
            }
            let response = Self.hmacHex(tokenLocal, "pr-cli-v1|" + client + "|" + server) ?? ""
            sendRaw("HELLO \(client) \(response)")
        } else if line == "ERR unknown", helloPending {
            helloPending = false
            chalClientNonce = nil
            legacyOpen = true
            sendRaw("HELLO")
            markConnected()
        } else if line == "ERR AUTH" {
            helloPending = false
            publish(false, false, "auth rejected")
            closeSocket()
        } else if line.hasPrefix("OK LanSim") {
            if helloPending {
                helloPending = false
                chalClientNonce = nil
                markConnected()
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.onLine?(line)
        }
    }

    private func markConnected() {
        startHeartbeat()
        publish(true, true, "connected")
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        timer.schedule(deadline: .now() + 15, repeating: 20)
        timer.setEventHandler { [weak self] in
            self?.sendRaw("PING")
        }
        heartbeat = timer
        timer.resume()
    }

    private func sendRaw(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        lock.lock()
        if fd >= 0 {
            data.withUnsafeBytes { writeAll(fd, $0.baseAddress, data.count) }
        }
        lock.unlock()
    }

    private func writeAll(_ fd: Int32, _ base: UnsafeRawPointer?, _ count: Int) {
        guard let base else { return }
        var off = 0
        while off < count {
            let n = write(fd, base.advanced(by: off), count - off)
            if n <= 0 { break }
            off += n
        }
    }

    private func closeSocket() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            shutdown(current, SHUT_RDWR)
            close(current)
        }
    }

    private func publish(_ connected: Bool, _ attested: Bool, _ status: String) {
        DispatchQueue.main.async {
            self.isConnected = connected
            self.isAttested = attested
            self.status = status
            self.onState?(connected, attested, status)
        }
    }

    private static func openSocket(host: String, port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            close(fd)
            return -1
        }
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            return -1
        }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    private static func makeNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacHex(_ key: String, _ message: String) -> String? {
        guard !key.isEmpty else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(key.utf8))
        )
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }
}
