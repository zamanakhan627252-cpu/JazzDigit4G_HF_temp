import AVFoundation
import Combine
import CryptoKit
import Foundation
import Security

/// Client for LanSimDaemon on a rooted Android SIM phone.
///
/// Control: TCP 47600 (line protocol). Audio: TCP 47602, PCM16 mono 16 kHz,
/// 20 ms frames with a 2-byte big-endian length prefix.
final class LanSimClient: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var inCall = false
    @Published private(set) var answered = false
    @Published private(set) var ringing = false
    @Published private(set) var status = "idle"
    @Published private(set) var log: [String] = []
    @Published private(set) var sims: [LanSimSim] = []
    @Published private(set) var peerName = ""
    @Published private(set) var moduleKeyId: String?
    @Published private(set) var moduleFingerprint: String?

    private var pairingToken = ""
    /* Mutual challenge: the token is never sent, only HMAC proofs. */
    private var chalClientNonce: String?
    private var helloPending = false
    /// True when the SIM phone answered the challenge with `ERR unknown`: a
    /// daemon built before the pairing handshake. Control still works, but
    /// that daemon has no audio channel, so audio stays off.
    private(set) var legacyOpenMode = false
    @Published private(set) var micMuted = false
    private(set) var speakerOn = false
    /// Called on the main thread when the SIM phone reports a ringing call.
    var onIncomingCall: ((String) -> Void)?
    /// Called on the main thread whenever a STATE line arrives.
    var onStateChange: (() -> Void)?

    private let session = AVAudioSession.sharedInstance()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let controlQueue = DispatchQueue(label: "lan.sim.control")
    private let audioQueue = DispatchQueue(label: "lan.sim.audio")
    private let controlWriteQueue = DispatchQueue(label: "lan.sim.control.write")
    private let heartbeatQueue = DispatchQueue(label: "lan.sim.heartbeat")
    private let audioWriteQueue = DispatchQueue(label: "lan.sim.audio.write")
    private let lock = NSLock()
    private let audioPendingLock = NSLock()

    private var ctrlFD: Int32 = -1
    private var audioFD: Int32 = -1
    private var peerHost = ""
    private var running = false
    private var heartbeat: DispatchSourceTimer?
    private var lastPong = Date()
    private var pendingAudioWrites = 0
    private var queuedPlaybackFrames = 0
    private let maxQueuedPlaybackFrames = 16000   // 1 s at 16 kHz
    // 150 ms prime / 60 ms low water. The Daemon now delivers an exactly
    // 16 kHz stream from a deadline-paced sender, so a small buffer is enough;
    // the old 750 ms was only needed while the Digit starved the stream.
    private let prebufferFrames = 2400           // 150 ms at 16 kHz
    private let lowWaterFrames = 960             // 60 ms at 16 kHz
    private var playbackPrimed = false
    private var rebuffering = false
    private var playerAttached = false
    private var tapInstalled = false
    private var micConverter: AVAudioConverter?
    /// True between a successful `startAudio()` and `stopAudio()`.
    private var audioActive = false
    /// The input format the tap and converter were built for. A route change
    /// (receiver -> speaker) can change it, and the old converter then feeds
    /// the far end nothing.
    private var tapFormat: AVAudioFormat?
    private var routeObserver: NSObjectProtocol?
    private var configObserver: NSObjectProtocol?
    private var lastRebuildAt = Date.distantPast
    /// Sample rate the SIM phone is actually streaming, measured from the
    /// frames themselves. Daemons differ: 16 kHz on the A04, ~32 kHz on the
    /// Digit's patched HAL. 0 means "same as playbackFormat".
    private var streamRate: Double = 0
    private var rateWindowSamples = 0
    private var rateWindowStart: Date?
    private var rateConverter: AVAudioConverter?
    private var rateConverterRate: Double = 0
    private var audioFramesReceived = 0
    /// The relay mic is only opened once the SIM phone has proven it sends
    /// call audio. A device that loops the uplink back into the downlink
    /// (this Digit does) turns a live mic into a feedback howl.
    private var uplinkEnabled = false
    private var downlinkLoudFrames = 0

    private let playbackFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!

    init() {
        // Changing the output route (notably the receiver -> speaker toggle)
        // makes iOS reconfigure the audio session: the engine can stop, and the
        // input node can change sample rate. Both leave the relay silent until
        // the graph is rebuilt. Watching the engine configuration as well as
        // the route catches both cases.
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.audioActive else { return }
            self.note("route changed: \(self.routeSummary())")
            self.applySpeaker()
            // The engine may not have stopped yet when the notification
            // arrives; check again once the new route has settled.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.audioActive else { return }
                self.recoverAudioIfNeeded("route change")
            }
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.audioActive else { return }
            self.note("engine configuration changed")
            self.scheduleAudioRebuild("engine configuration")
        }
    }

    // MARK: - Public

    /// Broadcast discovery on UDP 47603. Returns the source IP of the Digit.
    /// Used when the saved host is missing or no longer answers.
    func discover(timeout: TimeInterval = 1.0, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            defer { close(fd) }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes,
                       socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv,
                       socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(47603).bigEndian
            addr.sin_addr.s_addr = inet_addr("255.255.255.255")

            let msg = Array("LANSIM?".utf8)
            let sent = msg.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafePointer(to: &addr) { ptr in
                    sendto(fd, base, raw.count, 0,
                           UnsafeRawPointer(ptr).assumingMemoryBound(to: sockaddr.self),
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard sent > 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            var from = sockaddr_in()
            var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
            var buf = [UInt8](repeating: 0, count: 256)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recvfrom(fd, base, raw.count, 0,
                                withUnsafeMutablePointer(to: &from) { ptr in
                                    UnsafeMutableRawPointer(ptr)
                                        .assumingMemoryBound(to: sockaddr.self)
                                },
                                &flen)
            }
            guard n > 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            guard text.hasPrefix("LANSIM") else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var a = from.sin_addr
            host.withUnsafeMutableBufferPointer { dst in
                _ = inet_ntop(AF_INET, &a, dst.baseAddress,
                              socklen_t(INET_ADDRSTRLEN))
            }
            let ip = host.withUnsafeBufferPointer { buf in
                String(cString: buf.baseAddress!)
            }
            DispatchQueue.main.async { completion(ip) }
        }
    }

    func connect(host: String, token: String = "") {
        // One choke point for every connect path (launch, reconnect, pairing
        // screen): no relay link without a database-authorized account.
        guard RelayAccess.shared.isAllowed else {
            note("relay is not authorized; not connecting")
            return
        }
        let supplied = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if supplied.isEmpty {
            // Reconnects and a fresh install have no token to type: use the one
            // fetched from the account.
            pairingToken = KeychainStore.string("lanPairingToken") ?? ""
        } else {
            pairingToken = supplied
            KeychainStore.set(supplied, for: "lanPairingToken")
            UserDefaults.standard.removeObject(forKey: "lanPairingToken")
        }
        disconnect()
        running = true
        status = "connecting"
        controlQueue.async { [weak self] in
            guard let self else { return }
            let fd = Self.openSocket(host: host, port: 47600)
            guard fd >= 0 else { self.fail("control connect failed"); return }
            self.ctrlFD = fd
            self.peerHost = host
            self.helloPending = false
            self.chalClientNonce = nil
            self.legacyOpenMode = false
            if self.pairingToken.isEmpty {
                // Open/bench mode: the daemon has no token configured.
                self.sendLine("HELLO")
                self.sendLine("SIMS")
                self.markConnected()
            } else {
                let nonce = Self.makeNonce()
                self.chalClientNonce = nonce
                self.helloPending = true
                self.sendLine("CHAL " + nonce)
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                    guard let self, self.helloPending else { return }
                    self.fail("SIM phone did not answer the authentication challenge")
                    self.disconnect()
                }
            }

            var buffer = [UInt8](repeating: 0, count: 1024)
            var pending = Data()
            while self.running {
                let n = recv(fd, &buffer, buffer.count, 0)
                if n <= 0 { break }
                pending.append(contentsOf: buffer[0..<n])
                while let idx = pending.firstIndex(of: 0x0A) {
                    let lineData = pending[..<idx]
                    pending.removeSubrange(...idx)
                    let line = String(decoding: lineData, as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    if !line.isEmpty { self.handle(line) }
                }
            }
            self.note("control closed")
            self.heartbeat?.cancel()
            self.heartbeat = nil
            self.stopAudio()
            DispatchQueue.main.async {
                self.connected = false
                self.inCall = false
                self.status = "disconnected"
            }
        }
    }

    func disconnect() {
        running = false
        heartbeat?.cancel()
        heartbeat = nil
        stopAudio()
        lock.lock()
        if ctrlFD >= 0 { close(ctrlFD); ctrlFD = -1 }
        if audioFD >= 0 { close(audioFD); audioFD = -1 }
        lock.unlock()
        DispatchQueue.main.async {
            self.connected = false
            self.inCall = false
            self.status = "disconnected"
            self.sims = []
            self.peerName = ""
        }
    }

    func call(_ number: String, subId: Int = 2) {
        let n = number.filter { $0.isNumber || "+*#".contains($0) }
        if n.isEmpty { return }
        sendLine("CALL \(n) \(subId)")
        note("-> CALL \(n) (sub \(subId))")
        refreshState()
    }

    func hangup() {
        sendLine("HANGUP")
        note("-> HANGUP")
    }

    func refreshState() {
        sendLine("STATE")
    }

    /// Answer the ringing call on the SIM phone.
    func answer() {
        sendLine("ANSWER")
        note("-> ANSWER")
    }

    /// Decline the ringing call on the SIM phone.
    func reject() {
        sendLine("REJECT")
        note("-> REJECT")
    }

    /// Clears per-call state so a later RING cannot inherit `answered`.
    func resetCallState() {
        DispatchQueue.main.async {
            self.inCall = false
            self.answered = false
            self.ringing = false
            self.status = "idle"
        }
    }

    func setSpeaker(_ on: Bool) {
        speakerOn = on
        applySpeaker()
    }

    /// Route call audio to the loudspeaker or the receiver.
    ///
    /// iOS resets the override whenever the route changes (engine start, a
    /// Bluetooth device appearing, CallKit activating audio), so the choice is
    /// re-applied on every route change, not just when the button is tapped.
    /// CallKit owns the audio route while its UI is up; overriding the output
    /// port here made the system Speaker button snap back to the receiver.
    var systemOwnsAudioRoute = false

    private func applySpeaker() {
        guard !systemOwnsAudioRoute else { return }
        let want: AVAudioSession.PortOverride = speakerOn ? .speaker : .none
        do {
            try session.setActive(true)
            try session.overrideOutputAudioPort(want)
            note("speaker=\(speakerOn) out=\(session.currentRoute.outputs.map(\.portType.rawValue))")
        } catch {
            note("speaker=\(speakerOn) failed: \(error.localizedDescription)")
            // The override commonly fails in the instant the route is still
            // settling; retry once shortly after.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                do {
                    try self.session.overrideOutputAudioPort(want)
                    self.note("speaker=\(self.speakerOn) retry ok")
                } catch {
                    self.note("speaker retry failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func setMicMuted(_ muted: Bool) {
        DispatchQueue.main.async { self.micMuted = muted }
        if !muted { uplinkEnabled = true }   // explicit override by the user
        note(muted ? "mic muted" : "mic live")
    }

    // MARK: - Control

    private func handle(_ line: String) {
        note("<- \(line)")
        if line == "PONG" {
            lock.lock()
            lastPong = Date()
            lock.unlock()
        } else if line.hasPrefix("CHALR ") {
            let parts = line.split(separator: " ")
            guard parts.count >= 3, let client = chalClientNonce else {
                fail("bad authentication challenge")
                disconnect()
                return
            }
            let server = String(parts[1])
            let proof = String(parts[2]).lowercased()
            let expected = Self.hmacHex(pairingToken, "pr-srv-v1|" + client + "|" + server)
            guard let expected, expected == proof else {
                fail("SIM phone failed authentication (possible spoof)")
                disconnect()
                return
            }
            let response = Self.hmacHex(pairingToken, "pr-cli-v1|" + client + "|" + server) ?? ""
            sendLine("HELLO \(client) \(response)")
        } else if line == "ERR unknown", helloPending {
            // A daemon built before the pairing challenge answers CHAL with
            // ERR unknown. The control protocol is otherwise the same, so
            // fall back to the open greeting instead of dropping the link.
            // Audio stays off: that daemon has no audio channel either.
            helloPending = false
            chalClientNonce = nil
            legacyOpenMode = true
            note("SIM phone has no pairing challenge; using open mode")
            sendLine("HELLO")
            sendLine("SIMS")
            markConnected()
        } else if line == "ERR AUTH" {
            if helloPending {
                fail("Pairing code rejected. Check the code on the SIM phone.")
            }
            disconnect()
        } else if line.hasPrefix("OK LanSim") {
            let parts = line.split(separator: " ")
            let key = parts.count > 3 ? String(parts[3]) : ""
            let fp = parts.count > 4 ? String(parts[4]) : ""
            // A real module key id is 8 hex characters. The Digit has no
            // provisioned module key and reports its model name here; treating
            // that as a key made the server flag a module clone when the same
            // account had already bound an A04 key.
            let isModuleKey = key.count == 8 && key.allSatisfy { $0.isHexDigit }
            DispatchQueue.main.async {
                self.moduleKeyId = isModuleKey ? key : nil
                self.moduleFingerprint =
                    (isModuleKey && !fp.isEmpty && fp != "-") ? fp : nil
            }
            if helloPending {
                helloPending = false
                chalClientNonce = nil
                sendLine("SIMS")
                markConnected()
            }
        } else if line.hasPrefix("RING") {
            let number = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            let value = number == "-" ? "" : number
            DispatchQueue.main.async {
                // A new ring supersedes any state left over from the last call.
                self.inCall = false
                self.answered = false
                self.ringing = true
                self.status = "ringing"
                self.onIncomingCall?(value)
            }
        } else if line.hasPrefix("STATE") {
            let call = line.contains("inCall=1")
            let answered = line.contains("conn=") ? line.contains("conn=1") : call
            let ringingNow = line.contains("ring=1")
            DispatchQueue.main.async {
                self.inCall = call
                self.answered = answered
                self.ringing = ringingNow
                self.status = answered ? "in call" : (call ? "calling" : (ringingNow ? "ringing" : "idle"))
                self.onStateChange?()
            }
        } else if line.hasPrefix("SIM ") {
            let parts = line.split(separator: " ", maxSplits: 4)
            guard parts.count >= 5,
                  let subId = Int(parts[1]),
                  let slot = Int(parts[2]) else { return }
            let number = String(parts[3])
            let label = String(parts[4]).trimmingCharacters(in: .whitespaces)
            let sim = LanSimSim(
                subId: subId,
                slot: slot,
                number: number == "-" ? "" : number,
                label: label
            )
            DispatchQueue.main.async {
                self.sims = (self.sims.filter { $0.subId != sim.subId } + [sim])
                    .sorted { $0.slot < $1.slot }
            }
        } else if line.hasPrefix("OK SIMS") {
            let rest = line.dropFirst("OK SIMS".count).trimmingCharacters(in: .whitespaces)
            let tokens = rest.split(separator: " ", maxSplits: 1)
            if tokens.count > 1 {
                let name = String(tokens[1]).trimmingCharacters(in: .whitespaces)
                DispatchQueue.main.async { self.peerName = name }
            }
        }
    }

    private func sendLine(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        // Never write from the caller's thread: the UI calls this, and a full
        // socket buffer would block the main thread.
        controlWriteQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.ctrlFD >= 0 else { return }
            data.withUnsafeBytes { self.writeAll(self.ctrlFD, $0.baseAddress, data.count) }
        }
    }

    /// send(2) can write fewer bytes than asked; a partial write desyncs the
    /// 2-byte-length framing and sounds like garbled audio.
    private func writeAll(_ fd: Int32, _ base: UnsafeRawPointer?, _ count: Int) {
        guard let base, count > 0 else { return }
        var sent = 0
        while sent < count {
            let n = send(fd, base.advanced(by: sent), count - sent, 0)
            if n <= 0 { return }
            sent += n
        }
    }

    private func note(_ line: String) {
        DispatchQueue.main.async {
            self.log.append(line)
            if self.log.count > 200 { self.log.removeFirst(self.log.count - 200) }
        }
    }

    /// PING every 5 s; a half-open socket (network change, hotspot drop) is
    /// dropped after 15 s of silence so PhoneModel can reconnect.
    private func startHeartbeat() {
        heartbeat?.cancel()
        // A separate queue: controlQueue is blocked reading the socket, so a
        // timer on it would never fire (that is why PING never ran before).
        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            self.lock.lock()
            let stale = Date().timeIntervalSince(self.lastPong) > 15
            self.lock.unlock()
            if stale {
                self.note("heartbeat lost; dropping the link")
                self.lock.lock()
                if self.ctrlFD >= 0 {
                    shutdown(self.ctrlFD, SHUT_RDWR)
                    close(self.ctrlFD)
                    self.ctrlFD = -1
                }
                self.lock.unlock()
                return
            }
            self.sendLine("PING")
            // Also poll the call state while idle: a call can exist on the SIM
            // phone with no UI here (the app was restarted mid-call). The app
            // adopts it instead of leaving the line stuck.
            self.sendLine("STATE")
        }
        heartbeat = timer
        timer.resume()
    }

    private func markConnected() {
        lock.lock()
        lastPong = Date()
        lock.unlock()
        startHeartbeat()
        note("control authenticated")
        DispatchQueue.main.async {
            self.connected = true
            self.status = "connected"
        }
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

    private func fail(_ reason: String) {
        note(reason)
        DispatchQueue.main.async {
            self.connected = false
            self.status = reason
        }
    }

    // MARK: - Audio

    func startAudio() {
        if engine.isRunning { return }
        // A new call starts a new stream: drop last call's measured rate.
        streamRate = 0
        rateWindowSamples = 0
        rateWindowStart = nil
        audioFramesReceived = 0
        uplinkEnabled = false
        downlinkLoudFrames = 0
        do {
            // A fresh audio stream per call: the daemon drops the previous one
            // on accept, so no frames from an earlier call can be played.
            if audioFD < 0 {
                let fd = Self.openSocket(host: peerHost, port: 47602)
                guard fd >= 0 else { note("audio connect failed"); return }
                audioFD = fd
            }
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [])
            try session.setActive(true)
            try session.overrideOutputAudioPort(speakerOn ? .speaker : .none)

            if !playerAttached {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
                playerAttached = true
            }

            let input = engine.inputNode
            let hardware = input.inputFormat(forBus: 0)
            if !tapInstalled {
                micConverter = AVAudioConverter(from: hardware, to: playbackFormat)
                input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, _ in
                    self?.sendMic(buffer)
                }
                tapInstalled = true
                tapFormat = hardware
            }
            engine.prepare()
            try engine.start()
            audioActive = true
            playbackPrimed = false
            rebuffering = false
            audioPendingLock.lock()
            queuedPlaybackFrames = 0
            audioPendingLock.unlock()
            applySpeaker()
            note("audio started sr=\(Int(hardware.sampleRate)) ch=\(hardware.channelCount)")
            audioQueue.async { [weak self] in self?.receiveAudio() }
            // A SIM phone with no audio route accepts the socket and sends
            // nothing. Say so instead of pretending the call has audio.
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self else { return }
                if self.audioActive && self.audioFramesReceived == 0 {
                    self.note("no audio frames from the SIM phone (no audio route?)")
                }
            }
            // The relay taps the SIM phone's VOICE_DOWNLINK and injects the
            // uplink separately, so opening the mic cannot howl. Open it a
            // moment after the audio starts regardless of what the far end is
            // doing: waiting for them to speak left the caller unheard.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.audioActive else { return }
                self.uplinkEnabled = true
                self.note("relay mic on")
            }
        } catch {
            note("audio failed: \(error.localizedDescription)")
        }
    }

    func stopAudio() {
        audioActive = false
        playbackPrimed = false
        rebuffering = false
        audioPendingLock.lock()
        queuedPlaybackFrames = 0
        audioPendingLock.unlock()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        player.stop()
        engine.stop()
        micConverter = nil
        tapFormat = nil
        speakerOn = false
        lock.lock()
        if audioFD >= 0 { close(audioFD); audioFD = -1 }
        lock.unlock()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Rebuilds the graph if the route change left it unusable. A healthy
    /// running engine with the same hardware format is left alone: rebuilding
    /// on every notification would restart the audio in a loop.
    private func recoverAudioIfNeeded(_ reason: String) {
        let hardware = engine.inputNode.inputFormat(forBus: 0)
        if engine.isRunning, let tapFormat, sameFormat(tapFormat, hardware) { return }
        scheduleAudioRebuild(reason)
    }

    private func scheduleAudioRebuild(_ reason: String) {
        // The rebuild reconfigures the session and can post another
        // notification; the cooldown stops that from looping.
        let now = Date()
        if now.timeIntervalSince(lastRebuildAt) < 1.0 { return }
        lastRebuildAt = now
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.audioActive else { return }
            self.rebuildAudioGraph(reason)
        }
    }

    private func rebuildAudioGraph(_ reason: String) {
        guard audioActive else { return }
        do {
            try session.setActive(true)
            try session.overrideOutputAudioPort(speakerOn ? .speaker : .none)

            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            tapFormat = nil
            if engine.isRunning { engine.stop() }

            // The old connections were built for the previous hardware format
            // and are invalid after a configuration change.
            if playerAttached {
                engine.disconnectNodeOutput(player)
            }
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            playerAttached = true

            let input = engine.inputNode
            let hardware = input.inputFormat(forBus: 0)
            micConverter = AVAudioConverter(from: hardware, to: playbackFormat)
            input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, _ in
                self?.sendMic(buffer)
            }
            tapInstalled = true
            tapFormat = hardware

            engine.prepare()
            try engine.start()
            playbackPrimed = false
            rebuffering = false
            audioPendingLock.lock()
            queuedPlaybackFrames = 0
            audioPendingLock.unlock()
            note("audio rebuilt after \(reason) sr=\(Int(hardware.sampleRate)) "
                 + "ch=\(hardware.channelCount) out=\(routeSummary())")
        } catch {
            note("audio rebuild failed: \(error.localizedDescription)")
        }
    }

    private func sameFormat(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.sampleRate == b.sampleRate
            && a.channelCount == b.channelCount
            && a.commonFormat == b.commonFormat
            && a.isInterleaved == b.isInterleaved
    }

    private func routeSummary() -> String {
        session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
    }

    private func sendMic(_ source: AVAudioPCMBuffer) {
        // Muted, or the SIM phone never sent call audio (feedback guard).
        guard uplinkEnabled, !micMuted, let converter = micConverter else { return }
        let ratio = playbackFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(Double(source.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: capacity) else {
            return
        }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return source
        }
        guard error == nil, output.frameLength > 0, let samples = output.int16ChannelData else { return }
        var data = Data(bytes: samples[0], count: Int(output.frameLength) * 2)
        if micMuted {
            // Keep the frame cadence so the far end gets silence, not a gap.
            data = Data(count: data.count)
        }
        sendAudio(data)
    }

    private func sendAudio(_ data: Data) {
        audioPendingLock.lock()
        if pendingAudioWrites >= 8 {
            audioPendingLock.unlock()
            return   // more than ~160 ms backed up: drop this mic frame
        }
        pendingAudioWrites += 1
        audioPendingLock.unlock()

        audioWriteQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.audioFD >= 0 {
                var offset = 0
                while offset < data.count {
                    let n = min(640, data.count - offset)
                    let part = data.subdata(in: offset..<(offset + n))
                    var header = UInt16(part.count).bigEndian
                    withUnsafeBytes(of: &header) {
                        self.writeAll(self.audioFD, $0.baseAddress, 2)
                    }
                    part.withUnsafeBytes {
                        self.writeAll(self.audioFD, $0.baseAddress, part.count)
                    }
                    offset += n
                }
            }
            self.lock.unlock()
            self.audioPendingLock.lock()
            self.pendingAudioWrites -= 1
            self.audioPendingLock.unlock()
        }
    }

    private func receiveAudio() {
        var header = [UInt8](repeating: 0, count: 2)
        while running && audioFD >= 0 {
            guard readExact(&header, 2) else { break }
            let length = Int(header[0]) << 8 | Int(header[1])
            if length <= 0 || length > 4096 { continue }
            var payload = [UInt8](repeating: 0, count: length)
            guard readExact(&payload, length) else { break }
            trackStreamRate(length / 2)
            noteDownlinkLevel(payload)
            play(payload)
        }
    }

    private func readExact(_ buffer: inout [UInt8], _ count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(audioFD, base.advanced(by: got), count - got, 0)
            }
            if n <= 0 { return false }
            got += n
        }
        return true
    }

    private func play(_ pcm: [UInt8]) {
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard frames > 0 else { return }

        // Daemons differ in what they put on the wire: 16 kHz on the A04,
        // ~32 kHz on the Digit's patched HAL. Playing the faster stream at
        // 16 kHz is fast and an octave high, so convert from the rate that
        // was actually measured to the player's format.
        if streamRate > 0, let converted = convert(pcm, frames: frames) {
            enqueue(converted)
            return
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: frames),
              let samples = buffer.int16ChannelData
        else { return }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }
            samples[0].update(from: base, count: Int(frames))
        }
        enqueue(buffer)
    }

    /// Resample one wire frame from the measured stream rate to playbackFormat.
    private func convert(_ pcm: [UInt8], frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if rateConverter == nil || rateConverterRate != streamRate {
            guard let inFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: streamRate,
                channels: 1,
                interleaved: true
            ), let converter = AVAudioConverter(from: inFormat, to: playbackFormat) else {
                return nil
            }
            rateConverter = converter
            rateConverterRate = streamRate
        }
        guard let converter = rateConverter else { return nil }
        let inFormat = converter.inputFormat
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames),
              let inSamples = inBuffer.int16ChannelData
        else { return nil }
        inBuffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }
            inSamples[0].update(from: base, count: Int(frames))
        }
        let ratio = playbackFormat.sampleRate / inFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: capacity) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }

    /// Queue a buffer for playback, keeping the end-to-end latency bounded.
    private func enqueue(_ buffer: AVAudioPCMBuffer) {
        let frames = buffer.frameLength

        audioPendingLock.lock()
        let backlog = queuedPlaybackFrames
        audioPendingLock.unlock()

        if backlog > maxQueuedPlaybackFrames {
            // The player fell behind (clock drift / stalled route). Flush the
            // queue instead of letting the delay grow to seconds.
            player.stop()
            player.reset()
            audioPendingLock.lock()
            queuedPlaybackFrames = 0
            audioPendingLock.unlock()
            playbackPrimed = false
            rebuffering = false
            note("playback backlog flushed (\(backlog / 16) ms)")
        }

        audioPendingLock.lock()
        queuedPlaybackFrames += Int(frames)
        let queued = queuedPlaybackFrames
        audioPendingLock.unlock()

        player.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
            guard let self else { return }
            self.audioPendingLock.lock()
            self.queuedPlaybackFrames = max(0, self.queuedPlaybackFrames - Int(frames))
            self.audioPendingLock.unlock()
        }

        if !playbackPrimed {
            if queued >= prebufferFrames {
                player.play()
                playbackPrimed = true
                rebuffering = false
                note("playback primed at \(queued / 16) ms")
            }
        } else if !rebuffering && queued < lowWaterFrames {
            player.pause()
            rebuffering = true
            note("playback rebuffer at \(queued / 16) ms")
        } else if rebuffering && queued >= prebufferFrames {
            player.play()
            rebuffering = false
            note("playback resumed at \(queued / 16) ms")
        }
    }

    /// Track whether the SIM phone is actually sending call audio (as opposed
    /// to digital silence). Any real frame above ~1% full scale counts.
    private func noteDownlinkLevel(_ pcm: [UInt8]) {
        var peak = 0
        var i = 0
        while i + 1 < pcm.count {
            let raw = UInt16(pcm[i]) | (UInt16(pcm[i + 1]) << 8)
            let v = Int(Int16(bitPattern: raw))
            let a = v < 0 ? -v : v
            if a > peak { peak = a }
            i += 2
        }
        if peak > 300 { downlinkLoudFrames += 1 }
    }

    /// Measure the sample rate on the wire from frame pacing. A daemon that
    /// sends 8 kHz audio framed as 320 samples arrives at ~25 fps, one that
    /// sends 32 kHz at ~100 fps; the playback rate has to follow the wire.
    private func trackStreamRate(_ samples: Int) {
        audioFramesReceived += 1
        rateWindowSamples += samples
        let now = Date()
        if rateWindowStart == nil { rateWindowStart = now }
        guard let start = rateWindowStart else { return }
        let elapsed = now.timeIntervalSince(start)
        guard elapsed >= 1.0 else { return }

        let measured = Double(rateWindowSamples) / elapsed
        let candidates: [Double] = [8000, 16000, 24000, 32000, 48000]
        if let nearest = candidates.min(by: { abs($0 - measured) < abs($1 - measured) }),
           abs(nearest - measured) / nearest < 0.15 {
            let target = abs(nearest - playbackFormat.sampleRate) < 500 ? 0 : nearest
            if abs(target - streamRate) > 1 {
                streamRate = target
                rateConverter = nil
                rateConverterRate = 0
                note("audio stream \(Int(nearest)) Hz")
            }
        }
        rateWindowSamples = 0
        rateWindowStart = now
    }

    // MARK: - Sockets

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
}

// MARK: - Discovery

/// One SIM in the SIM phone, as reported by the daemon's SIMS command.
struct LanSimSim: Identifiable, Hashable {
    let subId: Int
    let slot: Int
    let number: String
    let label: String

    var id: Int { subId }
}

/// One LAN SIM phone that answered the discovery broadcast.
struct LanSimPeer: Identifiable, Hashable {
    let host: String
    let name: String
    let controlPort: UInt16
    let audioPort: UInt16

    var id: String { host }
}

/// Finds LAN SIM phones on the local network.
///
/// The daemon answers a UDP broadcast on `port` with
/// `LANSIM <tcpPort> <audioPort> <name>`. `scan` blocks for up to `timeout`
/// seconds, so call it off the main thread.
enum LanSimDiscovery {
    static let port: UInt16 = 47603

    static func scan(timeout: TimeInterval = 1.6) -> [LanSimPeer] {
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

        var found: [String: LanSimPeer] = [:]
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
            let audio = UInt16(parts.count > 2 ? String(parts[2]) : "") ?? 47602
            let name = parts.count > 3 ? parts[3...].joined(separator: " ") : "SIM phone"

            var raw = from.sin_addr
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &raw, &host, socklen_t(host.count)) != nil else { continue }
            let address = String(cString: host)
            found[address] = LanSimPeer(host: address, name: name,
                                        controlPort: tcp, audioPort: audio)
        }
        return Array(found.values)
    }

    /// Limited broadcast plus every interface broadcast address, since some
    /// access points drop 255.255.255.255 but forward the subnet broadcast.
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
