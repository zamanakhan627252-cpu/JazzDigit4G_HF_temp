import Foundation
import CoreBluetooth
import Combine
import CryptoKit
import UIKit

// MARK: - Link mode

/// Which carrier the app uses for the relay. Bluetooth is the direct BLE link
/// to the Digit; Wi-Fi is for rooted Android SIM phones (e.g. A04) that expose
/// the LAN relay. The choice lives in Settings and drives the status glyph.
/// File-backed BLE diagnostics. `iosctl`/syslog does not surface NSLog from
/// this build, so the app writes a small log under Documents that can be pulled
/// with `iosctl app pull`.
func prbleLog(_ message: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "\(ts) \(message)\n"
    if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
       let data = line.data(using: .utf8) {
        let url = dir.appendingPathComponent("PhoneRelay-ble.log")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 128_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
    NSLog("PRBLE %@", message)
}

enum RelayLinkMode: String, CaseIterable, Identifiable {
    case bluetooth
    case wifi

    var id: String { rawValue }
    var title: String { self == .bluetooth ? "Bluetooth" : "Wi-Fi" }

    /// First-run default: a phone that has already seen the Digit stays on
    /// Bluetooth; a phone paired to a Wi-Fi SIM phone keeps Wi-Fi; everything
    /// else starts on Bluetooth.
    static var defaultRawValue: String {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "com.labnexus.phonerelay.peripheral") != nil {
            return RelayLinkMode.bluetooth.rawValue
        }
        let host = defaults.string(forKey: "lanSimHost") ?? ""
        return (host.isEmpty ? RelayLinkMode.bluetooth : .wifi).rawValue
    }

    static var current: RelayLinkMode {
        let raw = UserDefaults.standard.string(forKey: "relayLinkMode") ?? defaultRawValue
        return RelayLinkMode(rawValue: raw) ?? .bluetooth
    }
}

// MARK: - Wire protocol
//
// The SIM phone is a BLE peripheral that speaks newline-terminated text lines
// (the same vocabulary as its RFCOMM/LAN control channel):
//
//   app -> device : PING | ANSWER | HANGUP | DIAL <base64(num)> | DTMF <d> |
//                   HFKEEP 0|1 | CHAL <base64(nonce)> | AUTHOK | AUTHNO
//   device -> app : STATE INCOMING|DIALING|ACTIVE|HELD|ENDED | PING | PONG |
//                   ATT <device_id> <pub_b64> <sig_b64> [cert]
//
// Notifications arrive in 20-byte chunks; lines are reassembled here.

enum RelayOp: String {
    case ping = "PING"
    case answer = "ANSWER"
    case hangup = "HANGUP"
    case dial = "DIAL"
    case dtmf = "DTMF"
    case hfKeep = "HFKEEP"
    case chal = "CHAL"
    case authOk = "AUTHOK"
    case authNo = "AUTHNO"
}

protocol RelayLinkDelegate: AnyObject {
    func relayLink(_ link: RelayLinkManager, ready: Bool)
    /// Raw protocol line from the SIM phone, e.g. "STATE ACTIVE".
    func relayLink(_ link: RelayLinkManager, line: String)
    /// Parsed attestation response (device id, public key, signature, cert).
    func relayLink(_ link: RelayLinkManager, attestation: [String])
}

protocol BleLinkDelegate: AnyObject {
    func bleLink(_ link: BleLink, ready: Bool)
    func bleLink(_ link: BleLink, line: String)
}

// MARK: - Link manager

final class RelayLinkManager: NSObject, ObservableObject, BleLinkDelegate {
    static let shared = RelayLinkManager()

    /// True once the BLE service and both characteristics are discovered and
    /// TX notifications are enabled. Drives the Bluetooth status indicator.
    @Published private(set) var isReady = false

    weak var delegate: RelayLinkDelegate?
    let ble = BleLink()

    /// Set once the Digit has verified us (we sent AUTHOK). Control commands
    /// must not be dropped while the link is momentarily down, or the call can
    /// outlive the UI (observed: HANGUP lost during a mid-call BLE blip).
    @Published private(set) var isAttested = false

    private var callActive = false
    private var pendingHangup = false
    private var hangupUntilEnded = false
    private var hangupRetryTimer: Timer?
    private var hangupDeadline = Date.distantPast
    private var hangupLogTick = 0

    private override init() {
        super.init()
        ble.delegate = self
        ble.hasPendingHangup = { [weak self] in self?.hangupUntilEnded ?? false }
    }

    func start() {
        prbleLog("manager.start mode=\(RelayLinkMode.current.rawValue)")
        ble.start()
    }
    /// Background APNs wake: force an immediate BLE reconnect attempt.
    func wake() {
        prbleLog("manager.wake")
        ble.wake()
    }
    func appActivated() {
        ble.appActivated()
    }
    func stop() {
        prbleLog("manager.stop")
        attestRetryTimer?.invalidate()
        attestRetryTimer = nil
        hangupRetryTimer?.invalidate()
        hangupRetryTimer = nil
        pendingHangup = false
        hangupUntilEnded = false
        callActive = false
        ble.stop()
        isReady = false
    }

    /// Tell the link layer whether a relay call is active. While a call is
    /// active the link fails over to GATT over the Classic HFP ACL (CATT) if
    /// the LE link is dropped by 2.4 GHz coexistence during SCO.
    func setCallActive(_ active: Bool) {
        callActive = active
        prbleLog("manager.callActive=\(active)")
        ble.setCallActive(active)
    }

    /// Clear any queued command from a previous call before dialing.
    func prepareForNewCall() {
        hangupRetryTimer?.invalidate()
        hangupRetryTimer = nil
        pendingHangup = false
        hangupUntilEnded = false
        callActive = false
        ble.setCallActive(false)
        prbleLog("manager.prepareNewCall")
    }

    @discardableResult
    func ping() -> Bool { ble.sendLine("PING") }
    @discardableResult
    func answer() -> Bool { ble.sendLine("ANSWER") }
    @discardableResult
    func hangup() -> Bool {
        // Never gate this on attestation: the Digit accepts control frames on
        // any open link, and a stale `isAttested` flag here left a ringing GSM
        // call up after a lock-screen decline. Queue it while the link is down
        // and keep retrying until the Digit reports ENDED/IDLE.
        hangupUntilEnded = true
        pendingHangup = true
        hangupDeadline = Date().addingTimeInterval(180)
        hangupLogTick = 0
        if ble.sendLine("HANGUP") {
            pendingHangup = false
            prbleLog("hangup sent")
        } else {
            prbleLog("hangup queued (link down)")
        }
        callActive = false
        ble.setCallActive(false)
        startHangupRetryTimer()
        return true
    }
    @discardableResult
    func dial(_ number: String) -> Bool {
        let data = Data(number.utf8).base64EncodedString()
        return ble.sendLine("DIAL \(data)")
    }
    @discardableResult
    func dtmf(_ digit: Character) -> Bool { ble.sendLine("DTMF \(digit)") }
    @discardableResult
    func setKeptAlive(_ on: Bool) -> Bool { ble.sendLine(on ? "HFKEEP 1" : "HFKEEP 0") }

    /// Ask the Digit to (re)request the HFP SCO link. iOS does not always
    /// open SCO from the dualRoute audio session; the HF request at the
    /// moment the app's route is ready is what makes the modem audio flow.
    @discardableResult
    func hfSco() -> Bool { ble.sendLine("HFSCO") }

    /// Begin the mutual attestation: a random nonce, base64-encoded.
    func beginAttestation() {
        var nonce = [UInt8]()
        nonce.reserveCapacity(32)
        for _ in 0..<32 { nonce.append(UInt8.random(in: 0...255)) }
        let data = Data(nonce)
        attestNonces.append(data)
        if attestNonces.count > 5 { attestNonces.removeFirst() }
        lastChalAt = Date()
        ble.sendLine("CHAL \(data.base64EncodedString())")
    }

    private var attestRetryTimer: Timer?
    private var attestNonces: [Data] = []
    private var lastChalAt = Date.distantPast

    /// CHAL once, then retry only when no answer arrived for a long time.
    /// The ATT reply takes several seconds over the shared BLE link; the old
    /// 4 s timer replaced the nonce just before ATT arrived, so every signature
    /// check failed and the app answered AUTHNO forever.
    private func beginAttestationWithRetry() {
        beginAttestation()
        attestRetryTimer?.invalidate()
        attestRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.isAttested || !self.isReady {
                timer.invalidate()
                self.attestRetryTimer = nil
                return
            }
            if Date().timeIntervalSince(self.lastChalAt) < 10 { return }
            prbleLog("attest.retry")
            self.beginAttestation()
        }
    }
    /// The Digit's provisioned Ed25519 public key (base64).
    private let trustedDeviceKeys: Set<String> = [
        "SOjAOe8vipavmZ6qRPZQfXlwauvwEeP/SC1nIbT/RJI="
    ]

    /// ATT <device_id> <pub_b64> <sig_b64> [cert]
    private func handleAttestation(_ fields: [String]) {
        guard fields.count >= 4,
              !attestNonces.isEmpty,
              let pubData = Data(base64Encoded: fields[2]),
              let sigData = Data(base64Encoded: fields[3]) else {
            // Another app sharing the BLE link can cause an ATT frame for a
            // different CHAL/moment; ignore it and let the retry timer send a
            // fresh CHAL instead of replying AUTHNO into the shared stream.
            prbleLog("attestation malformed (ignored)")
            return
        }
        var verified = false
        if let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) {
            // Try every recent nonce: a delayed ATT for an earlier CHAL must
            // still verify if the timer issued a newer CHAL meanwhile.
            for nonce in attestNonces {
                let message = Data("PhoneRelay-attest-v1:".utf8) + nonce
                if key.isValidSignature(sigData, for: message) {
                    verified = true
                    break
                }
            }
        }
        let trusted = verified && trustedDeviceKeys.contains(fields[2])
        prbleLog("attestation device=\(fields[1]) verified=\(verified) trusted=\(trusted)")
        if !trusted { return }
        _ = ble.sendLine("AUTHOK")
        isAttested = true
        attestNonces.removeAll()
        flushPending()
        delegate?.relayLink(self, attestation: fields)
    }

    private func startHangupRetryTimer() {
        guard hangupRetryTimer == nil else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.hangupUntilEnded else {
                self.stopHangupRetryTimer()
                return
            }
            if Date() >= self.hangupDeadline {
                if !self.isReady {
                    // Never drop a queued HANGUP while the link was unavailable.
                    self.hangupDeadline = Date().addingTimeInterval(180)
                    prbleLog("hangup still pending (link down)")
                    return
                }
                prbleLog("hangup retry timeout")
                self.stopHangupRetryTimer()
                self.hangupUntilEnded = false
                self.pendingHangup = false
                return
            }
            if self.ble.sendLine("HANGUP") {
                if self.pendingHangup {
                    self.pendingHangup = false
                    prbleLog("queued HANGUP sent")
                } else {
                    prbleLog("hangup retry sent")
                }
            } else {
                self.hangupLogTick += 1
                if self.hangupLogTick == 1 || self.hangupLogTick % 10 == 0 {
                    prbleLog("hangup retry queued (link down)")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hangupRetryTimer = timer
    }

    private func stopHangupRetryTimer() {
        hangupRetryTimer?.invalidate()
        hangupRetryTimer = nil
    }

    private func flushPending() {
        guard isReady else { return }
        if pendingHangup {
            if ble.sendLine("HANGUP") {
                pendingHangup = false
                prbleLog("queued HANGUP sent after link ready")
                startHangupRetryTimer()
            }
        }
    }

    // MARK: BleLinkDelegate

    func bleLink(_ link: BleLink, ready: Bool) {
        prbleLog("manager.ready=\(ready)")
        let wasReady = isReady
        isReady = ready
        if !ready { isAttested = false }
        delegate?.relayLink(self, ready: ready)
        if ready && !wasReady {
            // Tell the Digit this is iOS before HFKEEP: it then keeps the
            // headset COD/HFP features and waits for the iPhone AG to link.
            _ = ble.sendLine("HELLO ios")
            setKeptAlive(true)
            flushPending()
            beginAttestationWithRetry()
            ping()
        }
    }

    func bleLink(_ link: BleLink, line: String) {
        if line.hasPrefix("ATT ") {
            handleAttestation(line.split(separator: " ").map(String.init))
            return
        }
        if line.hasPrefix("STATE ") {
            let state = String(line.dropFirst(6))
            if state == "ENDED" || state == "IDLE" {
                if hangupUntilEnded { prbleLog("hangup confirmed by STATE \(state)") }
                hangupUntilEnded = false
                pendingHangup = false
                stopHangupRetryTimer()
                callActive = false
                ble.setCallActive(false)
            }
        }
        if line == "PING" {
            // Any inbound packet proves the app is alive; keep the force-quit
            // watchdog notification pushed a full interval ahead.
            WatchdogNotification.shared.refresh()
            _ = ble.sendLine("PONG")
            return
        }
        delegate?.relayLink(self, line: line)
    }
}

// MARK: - BLE carrier

final class BleLink: NSObject {
    static let serviceUUID = CBUUID(string: "FB1E0010-54AA-431B-9D41-0229931C5475")
    static let rxUUID      = CBUUID(string: "FB1E0011-54AA-431B-9D41-0229931C5475")
    static let txUUID      = CBUUID(string: "FB1E0012-54AA-431B-9D41-0229931C5475")

    /// The vendor Bluetooth stack on the Digit does not publish the 128-bit
    /// service UUID in the advertising packet (only the local name), so iOS
    /// cannot filter by service. Discover by name once, then persist the
    /// peripheral identifier and reconnect with retrievePeripherals, which
    /// works in the background without scanning.
    static let deviceName = "Digit4G-Relay"

    private static let restoreKey = "com.labnexus.phonerelay.ble"
    private static let knownPeripheralKey = "com.labnexus.phonerelay.peripheral"
    private static let chunk = 18
    /// 2-byte chunk tag (0xFF 'P'): the Digit daemon demultiplexes RX chunks
    /// from PhoneRelay and DigitMessages so concurrent apps cannot corrupt
    /// each other's line assembly.
    private static let chunkTag: [UInt8] = [0xFF, 0x50]

    weak var delegate: BleLinkDelegate?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var txChar: CBCharacteristic?

    private var txQueue: [Data] = []
    private var writing = false
    private var lastWriteAt = Date.distantPast
    private var rxBuffer = Data()
    private var heartbeat: Timer?
    private var notifyRetries = 0
    private var notifyRetryTimer: Timer?
    private var connectTimeoutTimer: Timer?
    private var fastAttachTimer: Timer?
    private var forceResubscribe = false
    private var lastRxAt = Date.distantPast
    /// Bumped for every new connection attempt / connection state change. All
    /// deferred reconnect/timeout work captures the generation it was scheduled
    /// under and becomes a no-op once a newer attempt exists. Without this,
    /// overlapping 4 s timers from earlier attempts cancelled fresh connections
    /// and the app could never recover after one link timeout.
    private var attemptGen = 0
    private var connectTimeouts = 0
    private var connectFailures = 0

    /// Call-aware transport failover. While a call is active the SCO link
    /// occupies the 2.4 GHz radio and iOS drops the LE GATT connection. The
    /// Digit keeps its Classic HFP ACL up during the call, so iOS can carry
    /// GATT over BR/EDR (CATT) on that same ACL. The first connect request
    /// usually sits in LE; cancelling and re-issuing it opens Classic GATT in
    /// about a second, so attempts use a short backoff instead of a tight loop.
    private var callActive = false
    private var preferClassic = false
    private var classicAttemptTimer: Timer?
    private var classicWatchdogTimer: Timer?
    private var returnToLETimer: Timer?
    private var classicAttemptStartedAt: Date?
    private var classicAttempts = 0
    private var normalWatchdogTimer: Timer?
    private static let classicConnectTimeout: TimeInterval = 15.0
    private static let classicSetupTimeout: TimeInterval = 15.0
    private static let normalConnectTimeout: TimeInterval = 15.0
    private static let normalSetupTimeout: TimeInterval = 30.0
    var hasPendingHangup: (() -> Bool)?

    @discardableResult
    private func nextGen() -> Int {
        attemptGen += 1
        return attemptGen
    }

    // MARK: call-aware Classic GATT (CATT) failover

    func setCallActive(_ active: Bool) {
        let wasActive = callActive
        callActive = active
        prbleLog("link.callActive=\(active) preferClassic=\(preferClassic) isUp=\(isUp)")
        if active {
            returnToLETimer?.invalidate()
            returnToLETimer = nil
            if preferClassic {
                if !isUp && peripheral == nil && classicAttemptTimer == nil {
                    scheduleClassicAttempt(after: 0.35)
                }
            } else if !isUp {
                startClassicFailover("callActive.notUp")
            }
        } else if preferClassic && wasActive {
            if isUp {
                // Give the queued HANGUP time to drain before returning to LE.
                scheduleReturnToLE(reason: "callEnded", delay: 3.0)
            } else {
                // Call ended while the Classic attempt was still sitting in
                // LE. Cancelling and re-issuing it opens Classic GATT at once
                // so a queued HANGUP is delivered without waiting out LE.
                prbleLog("classic.reissue after callEnded")
                classicAttemptTimer?.invalidate()
                classicAttemptTimer = nil
                classicWatchdogTimer?.invalidate()
                classicWatchdogTimer = nil
                classicAttemptStartedAt = nil
                classicAttempts = 0
                if let p = peripheral {
                    peripheral = nil
                    rxChar = nil
                    txChar = nil
                    central?.cancelPeripheralConnection(p)
                }
                scheduleClassicAttempt(after: 0.35)
            }
        }
    }

    private func startClassicFailover(_ reason: String) {
        guard callActive else { return }
        let wasUp = isUp
        if preferClassic {
            prbleLog("classic.failover.retry reason=\(reason)")
        } else {
            prbleLog("classic.failover.begin reason=\(reason)")
        }
        preferClassic = true
        classicAttempts = 0
        returnToLETimer?.invalidate()
        returnToLETimer = nil
        classicAttemptTimer?.invalidate()
        classicAttemptTimer = nil
        classicWatchdogTimer?.invalidate()
        classicWatchdogTimer = nil
        classicAttemptStartedAt = nil
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        stopFastAttach()
        central?.stopScan()
        nextGen()
        if let p = peripheral {
            peripheral = nil
            rxChar = nil
            txChar = nil
            writing = false
            txQueue.removeAll()
            rxBuffer.removeAll()
            if wasUp { delegate?.bleLink(self, ready: false) }
            central?.cancelPeripheralConnection(p)
        }
        scheduleClassicAttempt(after: 0.35)
    }

    private func scheduleClassicAttempt(after delay: TimeInterval) {
        guard preferClassic, !isUp else { return }
        classicAttemptTimer?.invalidate()
        let gen = nextGen()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, gen == self.attemptGen,
                  self.preferClassic, !self.isUp else { return }
            self.classicAttemptTimer = nil
            self.beginClassicAttempt()
        }
        RunLoop.main.add(timer, forMode: .common)
        classicAttemptTimer = timer
    }

    private func nextClassicTimeout() -> TimeInterval {
        if !callActive { return 5.0 }
        switch classicAttempts {
        case 0: return 5.0
        case 1: return 10.0
        default: return BleLink.classicConnectTimeout
        }
    }

    private func beginClassicAttempt() {
        guard preferClassic, !isUp else { return }
        guard let central, central.state == .poweredOn else { return }
        if let p = peripheral {
            if classicAttemptStartedAt == nil { classicAttemptStartedAt = Date() }
            switch p.state {
            case .connecting:
                armClassicWatchdog(gen: attemptGen, after: nextClassicTimeout())
                return
            case .connected:
                if rxChar == nil || txChar == nil { p.discoverServices([BleLink.serviceUUID]) }
                armClassicWatchdog(gen: attemptGen, after: BleLink.classicSetupTimeout)
                return
            default:
                peripheral = nil
                rxChar = nil
                txChar = nil
            }
        }
        guard let idStr = UserDefaults.standard.string(forKey: BleLink.knownPeripheralKey),
              let id = UUID(uuidString: idStr),
              let p = central.retrievePeripherals(withIdentifiers: [id]).first else {
            prbleLog("classic.noKnown")
            if callActive {
                scheduleClassicAttempt(after: 1.0)
            } else {
                fallbackToLE(reason: "classicNoKnown")
            }
            return
        }
        classicAttemptStartedAt = Date()
        let gen = nextGen()
        peripheral = p
        p.delegate = self
        rxChar = nil
        txChar = nil
        if p.state == .connected {
            prbleLog("classic.attached id=\(p.identifier.uuidString)")
            p.discoverServices([BleLink.serviceUUID])
            armClassicWatchdog(gen: gen, after: BleLink.classicSetupTimeout)
        } else {
            let timeout = nextClassicTimeout()
            classicAttempts += 1
            prbleLog("classic.connect.begin id=\(p.identifier.uuidString) attempt=\(classicAttempts) timeout=\(Int(timeout))s")
            central.connect(p, options: nil)
            armClassicWatchdog(gen: gen, after: timeout)
        }
    }

    private func armClassicWatchdog(gen: Int, after seconds: TimeInterval) {
        classicWatchdogTimer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            self?.classicAttemptTimedOut(gen: gen)
        }
        RunLoop.main.add(timer, forMode: .common)
        classicWatchdogTimer = timer
    }

    private func classicAttemptTimedOut(gen: Int) {
        guard gen == attemptGen else { return }
        classicWatchdogTimer = nil
        guard preferClassic, !isUp else { return }
        let retry = callActive ||
            ((hasPendingHangup?() ?? false) && classicAttempts < 2)
        if retry {
            prbleLog("classic.timeout -> retry")
            if let p = peripheral {
                peripheral = nil
                rxChar = nil
                txChar = nil
                central?.cancelPeripheralConnection(p)
            }
            classicAttemptStartedAt = nil
            scheduleClassicAttempt(after: 0.5)
        } else {
            prbleLog("classic.timeout after callEnded -> fallback LE")
            fallbackToLE(reason: "classicTimeout")
        }
    }

    private func armNormalWatchdog(gen: Int, after seconds: TimeInterval, setup: Bool) {
        normalWatchdogTimer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            self?.normalAttemptTimedOut(gen: gen, setup: setup)
        }
        RunLoop.main.add(timer, forMode: .common)
        normalWatchdogTimer = timer
    }

    private func normalAttemptTimedOut(gen: Int, setup: Bool) {
        guard gen == attemptGen else { return }
        normalWatchdogTimer = nil
        guard !preferClassic, !isUp, let p = peripheral else { return }
        if setup {
            guard p.state == .connected else { return }
            prbleLog("setup.timeout -> reconnect")
        } else {
            guard p.state == .connecting else { return }
            if attachToConnected() { return }
            connectTimeouts += 1
            prbleLog("connect.timeout n=\(connectTimeouts) -> retry")
        }
        nextGen()
        peripheral = nil
        rxChar = nil
        txChar = nil
        writing = false
        txQueue.removeAll()
        rxBuffer.removeAll()
        stopFastAttach()
        central?.cancelPeripheralConnection(p)
        let delay = setup ? 1.0 : min(pow(2.0, Double(max(0, connectTimeouts - 1))), 15.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.isUp else { return }
            self.reconnect()
        }
    }

    private func fallbackToLE(reason: String) {
        guard preferClassic else { return }
        prbleLog("classic.fallback.le reason=\(reason)")
        preferClassic = false
        classicAttempts = 0
        classicAttemptTimer?.invalidate()
        classicAttemptTimer = nil
        classicWatchdogTimer?.invalidate()
        classicWatchdogTimer = nil
        returnToLETimer?.invalidate()
        returnToLETimer = nil
        classicAttemptStartedAt = nil
        nextGen()
        if let p = peripheral {
            peripheral = nil
            rxChar = nil
            txChar = nil
            writing = false
            txQueue.removeAll()
            rxBuffer.removeAll()
            central?.cancelPeripheralConnection(p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.callActive, !self.preferClassic else { return }
                self.reconnect()
            }
        } else {
            reconnect()
        }
    }

    private func scheduleReturnToLE(reason: String, delay: TimeInterval) {
        guard !callActive, preferClassic, isUp else { return }
        returnToLETimer?.invalidate()
        let gen = nextGen()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, gen == self.attemptGen,
                  !self.callActive, self.preferClassic else { return }
            self.returnToLETimer = nil
            if self.writing || !self.txQueue.isEmpty {
                self.scheduleReturnToLE(reason: "drain", delay: 1.0)
                return
            }
            self.classicAttemptTimer?.invalidate()
            self.classicAttemptTimer = nil
            self.classicWatchdogTimer?.invalidate()
            self.classicWatchdogTimer = nil
            self.classicAttemptStartedAt = nil
            self.classicAttempts = 0
            self.normalWatchdogTimer?.invalidate()
            self.normalWatchdogTimer = nil
            self.notifyRetryTimer?.invalidate()
            self.notifyRetryTimer = nil
            self.stopFastAttach()
            self.central?.stopScan()
            let wasUp = self.isUp
            self.preferClassic = false
            self.nextGen()
            prbleLog("classic.return.le reason=\(reason)")
            if let p = self.peripheral {
                self.peripheral = nil
                self.rxChar = nil
                self.txChar = nil
                self.writing = false
                self.txQueue.removeAll()
                self.rxBuffer.removeAll()
                if wasUp { self.delegate?.bleLink(self, ready: false) }
                self.central?.cancelPeripheralConnection(p)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, !self.callActive, !self.preferClassic else { return }
                    self.reconnect()
                }
            } else {
                self.reconnect()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        returnToLETimer = timer
    }

    private func linkDidBecomeReady() {
        normalWatchdogTimer?.invalidate()
        normalWatchdogTimer = nil
        if preferClassic {
            classicWatchdogTimer?.invalidate()
            classicWatchdogTimer = nil
            classicAttemptStartedAt = nil
            classicAttempts = 0
        }
        if !callActive && preferClassic && returnToLETimer == nil {
            scheduleReturnToLE(reason: "callEndedReady", delay: 3.0)
        }
    }

    /// A line may only be sent on an encrypted link: the CCCD write is protected,
    /// so `isNotifying` means iOS has paired (bonded) with the Digit.
    var isUp: Bool {
        peripheral?.state == .connected && rxChar != nil && (txChar?.isNotifying ?? false)
    }

    // MARK: lifecycle

    /// Called from a silent APNs wake: reconnect immediately instead of waiting
    /// for the 20 s heartbeat timer (which iOS may have suspended in background).
    func wake() {
        appActivated()
    }

    /// Called when the app returns to the foreground. iOS suspends unfiltered
    /// scans in the background but can leave `isScanning` reporting true; stop
    /// that stale scan and restart recovery so the Digit is found immediately.
    func appActivated() {
        guard central != nil else { start(); return }
        guard central?.state == .poweredOn else { return }
        if isUp {
            if !callActive && preferClassic && returnToLETimer == nil {
                scheduleReturnToLE(reason: "foreground", delay: 1.0)
            }
            // Foreground return after a long suspension: the Digit's idle
            // watchdog may have cleared its attested flag while the physical
            // link stayed up. Re-attest immediately instead of waiting up to
            // 20 s for the heartbeat timer.
            if Date().timeIntervalSince(lastRxAt) > 15 { recoverStaleLink() }
            return
        }
        if preferClassic {
            // Never drop an in-flight CATT attempt or a pending queued HANGUP
            // merely because the app came to the foreground.
            let recent = classicAttemptTimer != nil ||
                Date().timeIntervalSince(classicAttemptStartedAt ?? Date.distantPast)
                < BleLink.classicConnectTimeout
            if recent, let p = peripheral, p.state == .connecting || p.state == .connected {
                return
            }
            if recent && classicAttemptTimer != nil {
                return
            }
            if !callActive {
                fallbackToLE(reason: "foreground")
                return
            }
            // Active call with a stale/expired classic attempt: reset and
            // reissue a single clean Classic connect through reconnect().
            classicAttemptTimer?.invalidate()
            classicAttemptTimer = nil
            classicWatchdogTimer?.invalidate()
            classicWatchdogTimer = nil
            classicAttemptStartedAt = nil
            if let p = peripheral {
                peripheral = nil
                rxChar = nil
                txChar = nil
                central?.cancelPeripheralConnection(p)
            }
        }
        nextGen()
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        normalWatchdogTimer?.invalidate(); normalWatchdogTimer = nil
        stopFastAttach()
        central?.stopScan()
        if let p = peripheral, p.state != .connected {
            peripheral = nil
            rxChar = nil
            txChar = nil
            central?.cancelPeripheralConnection(p)
        }
        reconnect()
    }

    private func recoverStaleLink() {
        if callActive && !preferClassic {
            prbleLog("link.stale during call -> classic failover")
            startClassicFailover("staleDuringCall")
            return
        }
        if preferClassic && !callActive && !isUp {
            fallbackToLE(reason: "stale")
            return
        }
        prbleLog("link.stale -> reattest")
        lastRxAt = Date()
        guard let p = peripheral, p.state == .connected, let tx = txChar else {
            reconnect()
            return
        }
        _ = tx
        // Re-attest over the existing subscription instead of CCCD 0 -> 1
        // (the disable write fails while the other Digit app shares the link).
        forceResubscribe = false
        delegate?.bleLink(self, ready: false)
        delegate?.bleLink(self, ready: true)
    }

    func start() {
        prbleLog("ble.start existing=\(central == nil ? "no" : "yes")")
        guard central == nil else {
            if central?.state == .poweredOn, !isUp { appActivated() }
            return
        }
        // Enable Core Bluetooth state restoration so iOS can relaunch the app
        // for a BLE event after the system terminates it (memory pressure,
        // crash, reboot). A user force-quit still will not relaunch (Apple
        // TN3115) — the local watchdog notification covers that case.
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "com.labnexus.phonerelay.central"]
        )
        heartbeat = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.preferClassic {
                if self.isUp {
                    if !self.callActive && self.returnToLETimer == nil {
                        self.scheduleReturnToLE(reason: "heartbeat", delay: 1.0)
                    }
                    if Date().timeIntervalSince(self.lastRxAt) > 15 {
                        self.recoverStaleLink()
                    } else {
                        _ = self.sendLine("PING")
                    }
                } else if self.callActive {
                    if self.peripheral == nil && self.classicAttemptTimer == nil {
                        self.scheduleClassicAttempt(after: 0.35)
                    }
                } else {
                    if self.classicAttemptTimer != nil { return }
                    let recent = Date().timeIntervalSince(self.classicAttemptStartedAt ?? Date.distantPast)
                        < BleLink.classicConnectTimeout
                    if recent, let p = self.peripheral, p.state == .connecting || p.state == .connected {
                        return
                    }
                    self.fallbackToLE(reason: "heartbeat")
                }
                return
            }
            if self.isUp {
                // The Digit sends PING every ~8 s. If nothing arrived for 15 s
                // the physical link may still be up while the daemon dropped
                // its logical state (watchdog/restart): force CCCD 0->1 so the
                // daemon revives the link and we re-attest, instead of waiting
                // for the 1-minute "not connected" notification.
                if Date().timeIntervalSince(self.lastRxAt) > 15 {
                    self.recoverStaleLink()
                } else {
                    _ = self.sendLine("PING")
                }
                return
            }
            // Connected but notifications not enabled yet (pairing not
            // confirmed): keep trying the CCCD write.
            if let p = self.peripheral, p.state == .connected, let tx = self.txChar {
                if !tx.isNotifying { p.setNotifyValue(true, for: tx) }
                return
            }
            // Recover: saved identifier, an already-connected peripheral (the
            // shared link held by the other app, so the Digit is not
            // advertising), then a scan.
            self.reconnect()
        }
    }

    func stop() {
        nextGen()
        heartbeat?.invalidate(); heartbeat = nil
        notifyRetryTimer?.invalidate(); notifyRetryTimer = nil
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        fastAttachTimer?.invalidate(); fastAttachTimer = nil
        classicAttemptTimer?.invalidate(); classicAttemptTimer = nil
        classicWatchdogTimer?.invalidate(); classicWatchdogTimer = nil
        normalWatchdogTimer?.invalidate(); normalWatchdogTimer = nil
        returnToLETimer?.invalidate(); returnToLETimer = nil
        callActive = false
        preferClassic = false
        classicAttemptStartedAt = nil
        classicAttempts = 0
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        peripheral = nil; rxChar = nil; txChar = nil
        txQueue.removeAll(); writing = false; rxBuffer.removeAll()
        central?.stopScan()
    }

    /// Reconnect directly to the last-known peripheral identifier. Unlike a
    /// scan, this is allowed while the app is in the background (iOS forbids
    /// scanning without a service filter there), so the relay recovers after a
    /// link drop overnight without the user opening the app.
    /// Saved identifier → already-connected peripheral (another app on this
    /// iPhone holds the shared link, so the Digit is not advertising) → scan.
    private func reconnect() {
        guard let central, central.state == .poweredOn else {
            let st = central?.state.rawValue ?? CBManagerState.unknown.rawValue
            prbleLog("reconnect.skip central=\(central == nil ? "nil" : "yes") state=\(st)")
            return
        }
        if callActive {
            prbleLog("reconnect.callActive preferClassic=\(preferClassic)")
            if !preferClassic {
                startClassicFailover("reconnect")
            } else if peripheral == nil && classicAttemptTimer == nil {
                scheduleClassicAttempt(after: 0.35)
            }
            return
        }
        if preferClassic {
            if isUp {
                scheduleReturnToLE(reason: "reconnect", delay: 0.5)
                return
            }
            if classicAttemptTimer != nil { return }
            let recent = Date().timeIntervalSince(classicAttemptStartedAt ?? Date.distantPast)
                < BleLink.classicConnectTimeout
            if recent, let p = peripheral, p.state == .connecting || p.state == .connected {
                return
            }
            fallbackToLE(reason: "reconnect")
            return
        }
        if let p = peripheral, p.state == .connected {
            if rxChar == nil || txChar == nil { p.discoverServices([BleLink.serviceUUID]) }
            return
        }
        // A system-level connection may exist even when our CBPeripheral handle
        // is stuck in .connecting (or missing after an app relaunch). Attach to
        // the live GAP connection before cancelling/re-scanning.
        if attachToConnected() { return }
        if let p = peripheral {
            switch p.state {
            case .connecting:
                return
            default:
                // Stale disconnected handle: drop it so known/scan recovery can run.
                peripheral = nil
                rxChar = nil
                txChar = nil
            }
        }
        // In the foreground, scan and connect to the freshly discovered
        // peripheral. Do not reconnect by the saved identifier: that object can
        // be stale after a Digit reboot/address rotation and a pending connect
        // to it would sit forever. Background keeps using the saved identifier
        // because iOS forbids unfiltered scans there.
        if UIApplication.shared.applicationState == .active {
            beginScan()
            return
        }
        if connectKnown() { return }
        if attachToConnected() { return }
        beginScan()
    }

    @discardableResult
    private func connectKnown() -> Bool {
        guard let central, central.state == .poweredOn, peripheral == nil else { return false }
        guard let idStr = UserDefaults.standard.string(forKey: BleLink.knownPeripheralKey),
              let id = UUID(uuidString: idStr) else { return false }
        guard let p = central.retrievePeripherals(withIdentifiers: [id]).first else { return false }
        prbleLog("connect.known id=\(id.uuidString) state=\(p.state.rawValue)")
        if p.state == .connected {
            peripheral = p
            p.delegate = self
            p.discoverServices([BleLink.serviceUUID])
        } else {
            connect(p)
        }
        return true
    }

    @discardableResult
    private func attachToConnected() -> Bool {
        guard let central, central.state == .poweredOn else { return false }
        if let p = peripheral, p.state == .connected {
            if rxChar == nil || txChar == nil { p.discoverServices([BleLink.serviceUUID]) }
            return true
        }
        // Another app on this iPhone may hold the live shared link, or the
        // system connection may have completed while our handle was .connecting.
        let connected = central.retrieveConnectedPeripherals(withServices: [BleLink.serviceUUID])
        guard let p = connected.first(where: { $0.name == BleLink.deviceName }) ?? connected.first else {
            return false
        }
        if let current = peripheral, current === p {
            // Only treat the shared link as attached when CoreBluetooth really
            // reports this handle connected; a stale .connecting handle must
            // not make recovery think the link is up.
            guard p.state == .connected else { return false }
            if rxChar == nil || txChar == nil {
                p.discoverServices([BleLink.serviceUUID])
            }
            return true
        }
        prbleLog("attach.connected id=\(p.identifier.uuidString) name=\(p.name ?? "-") state=\(p.state.rawValue)")
        UserDefaults.standard.set(p.identifier.uuidString, forKey: BleLink.knownPeripheralKey)
        if p.state == .connected {
            connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
            normalWatchdogTimer?.invalidate(); normalWatchdogTimer = nil
            stopFastAttach()
            nextGen()
            peripheral = p
            p.delegate = self
            rxChar = nil; txChar = nil
            p.discoverServices([BleLink.serviceUUID])
        } else {
            connect(p)
        }
        return true
    }

    private func beginScan() {
        guard let central, central.state == .poweredOn else {
            let st = central?.state.rawValue ?? CBManagerState.unknown.rawValue
            prbleLog("scan.skip central=\(central == nil ? "nil" : "yes") state=\(st) periph=\(peripheral == nil ? "nil" : "yes")")
            return
        }
        if let p = peripheral {
            if p.state == .connected || p.state == .connecting {
                prbleLog("scan.skip central=yes state=\(central.state.rawValue) periph=yes")
                return
            }
            // Clear a stale disconnected handle instead of blocking forever.
            peripheral = nil
            rxChar = nil
            txChar = nil
        }
        guard !central.isScanning else { return }
        prbleLog("scan.begin")
        // Unfiltered on purpose: the Digit's advertising packet carries only
        // the local name (verified with a sniffer: service_uuids is empty), so a
        // service-filtered scan would never match. This is why a reconnect after
        // a Digit reboot needs the app in the foreground — see TODOS for the
        // follow-up to put the service UUID into the advertisement properly.
        // Allow duplicates so a cached/previous scan result cannot suppress the
        // Digit's next advertisement after a BLE drop.
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func connect(_ p: CBPeripheral) {
        prbleLog("connect.begin id=\(p.identifier.uuidString)")
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        normalWatchdogTimer?.invalidate(); normalWatchdogTimer = nil
        stopFastAttach()
        let gen = nextGen()
        peripheral = p
        p.delegate = self
        rxChar = nil; txChar = nil
        if p.state != .connected {
            central?.connect(p, options: nil)
        }
        // Never let a dropped CoreBluetooth connect callback wedge the link
        // forever (observed after a call and overnight). Cancel and retry with
        // backoff; the timeout is long enough for a normal LE connect first.
        armNormalWatchdog(gen: gen, after: BleLink.normalConnectTimeout, setup: false)
        startFastAttach(gen: gen)
    }

    /// The system link often comes up on an existing/shared CBPeripheral while
    /// our own connect callback is delayed. Poll retrieveConnectedPeripherals
    /// every 350 ms so we attach as soon as the link is up instead of waiting
    /// for the 4 s timeout.
    private func startFastAttach(gen: Int) {
        fastAttachTimer?.invalidate()
        var attempts = 0
        fastAttachTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard gen == self.attemptGen else {
                timer.invalidate(); self.fastAttachTimer = nil; return
            }
            if self.isUp || self.attachToConnected() {
                timer.invalidate()
                self.fastAttachTimer = nil
                return
            }
            attempts += 1
            if attempts >= 12 {
                timer.invalidate()
                self.fastAttachTimer = nil
            }
        }
    }

    private func stopFastAttach() {
        fastAttachTimer?.invalidate()
        fastAttachTimer = nil
    }

    // MARK: sending

    @discardableResult
    func sendLine(_ line: String) -> Bool {
        guard isUp, var data = (line + "\n").data(using: .utf8) else { return false }
        // A lost didWriteValueFor callback used to leave `writing` stuck true,
        // silently queueing every later command (DIAL included) forever.
        if writing && Date().timeIntervalSince(lastWriteAt) > 2.0 {
            writing = false
        }
        // The device reassembles lines; 20-byte writes work at the default MTU.
        while !data.isEmpty {
            let n = min(BleLink.chunk, data.count)
            var frame = Data(BleLink.chunkTag)
            frame.append(contentsOf: data.prefix(n))
            txQueue.append(frame)
            data = data.dropFirst(n)
        }
        pump()
        return true
    }

    private func pump() {
        guard !writing, let peripheral, let rxChar, !txQueue.isEmpty else { return }
        writing = true
        lastWriteAt = Date()
        peripheral.writeValue(txQueue.removeFirst(), for: rxChar, type: .withResponse)
    }

    // MARK: inbound

    private func feed(_ data: Data) {
        rxBuffer.append(data)
        while let idx = rxBuffer.firstIndex(of: 0x0A) {          // '\n'
            let lineData = rxBuffer.prefix(upTo: idx)
            rxBuffer = rxBuffer.suffix(from: rxBuffer.index(after: idx))
            guard var text = String(data: lineData, encoding: .utf8) else { continue }
            if text.hasSuffix("\r") { text.removeLast() }
            text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { delegate?.bleLink(self, line: text) }
        }
        if rxBuffer.count > 4096 { rxBuffer.removeAll() }        // runaway guard
    }
}

// MARK: - CBCentralManagerDelegate

extension BleLink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        prbleLog("central.state=\(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            reconnect()
        case .poweredOff, .unauthorized, .unsupported: delegate?.bleLink(self, ready: false)
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        prbleLog("restore.count=\(restored.count)")
        guard let first = restored.first else {
            reconnect()
            return
        }
        if first.state == .connected {
            let gen = nextGen()
            peripheral = first
            first.delegate = self
            rxChar = nil; txChar = nil
            prbleLog("restore.connected -> discover")
            first.discoverServices([BleLink.serviceUUID])
            // The restored object can claim .connected while the GATT session
            // is actually dead. If discovery does not produce a ready link,
            // drop it and scan fresh.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, gen == self.attemptGen, !self.isUp else { return }
                prbleLog("restore.discover.timeout -> rescan")
                if let p = self.peripheral { self.central?.cancelPeripheralConnection(p) }
                self.peripheral = nil
                self.rxChar = nil
                self.txChar = nil
                self.nextGen()
                self.reconnect()
            }
            return
        }
        prbleLog("restore.connect state=\(first.state.rawValue)")
        connect(first)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertised = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let known = UserDefaults.standard.string(forKey: BleLink.knownPeripheralKey)
        let matchesName = advertised == BleLink.deviceName
        let matchesId = known != nil && peripheral.identifier.uuidString == known
        guard matchesName || matchesId else { return }
        prbleLog("discover.target id=\(peripheral.identifier.uuidString) name=\(advertised ?? "-") rssi=\(RSSI)")
        central.stopScan()
        UserDefaults.standard.set(peripheral.identifier.uuidString,
                                  forKey: BleLink.knownPeripheralKey)
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else {
            prbleLog("connect.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        prbleLog("connected id=\(peripheral.identifier.uuidString) mode=\(preferClassic ? "classic" : "le")")
        connectTimeouts = 0
        connectFailures = 0
        normalWatchdogTimer?.invalidate()
        normalWatchdogTimer = nil
        let gen = nextGen()
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        classicAttemptTimer?.invalidate()
        classicAttemptTimer = nil
        stopFastAttach()
        lastRxAt = Date()
        writing = false
        notifyRetries = 0
        txQueue.removeAll()
        if preferClassic {
            // The Classic L2CAP channel is open; bound service discovery and
            // CCCD setup too, so a half-open handle cannot sit forever.
            armClassicWatchdog(gen: gen, after: BleLink.classicSetupTimeout)
        }
        peripheral.discoverServices([BleLink.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // A cancelled attempt that we already replaced fires its disconnect
        // callback late; never let it tear down or re-loop the current attempt.
        guard self.peripheral === peripheral else {
            prbleLog("disconnect.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        prbleLog("disconnected error=\(error?.localizedDescription ?? "none") callActive=\(callActive) preferClassic=\(preferClassic)")
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        stopFastAttach()
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        classicAttemptTimer?.invalidate()
        classicAttemptTimer = nil
        classicWatchdogTimer?.invalidate()
        classicWatchdogTimer = nil
        normalWatchdogTimer?.invalidate()
        normalWatchdogTimer = nil
        returnToLETimer?.invalidate()
        returnToLETimer = nil
        classicAttemptStartedAt = nil
        classicAttempts = 0
        rxChar = nil; txChar = nil
        writing = false
        txQueue.removeAll()
        rxBuffer.removeAll()
        self.peripheral = nil
        delegate?.bleLink(self, ready: false)
        let gen = nextGen()
        if callActive {
            // Mid-call LE loss: the existing HFP Classic ACL lets iOS open
            // GATT over BR/EDR (CATT). Leave the attempt pending; iOS needs
            // roughly 10-15 s to fall back from LE to CATT.
            if preferClassic {
                prbleLog("classic.failover.retry reason=linkLost")
            } else {
                prbleLog("classic.failover.begin reason=linkLost")
            }
            preferClassic = true
            classicAttemptStartedAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, gen == self.attemptGen, !self.isUp else { return }
                if self.preferClassic {
                    self.scheduleClassicAttempt(after: 0.05)
                } else {
                    self.reconnect()
                }
            }
            return
        }
        if preferClassic && (hasPendingHangup?() ?? false) {
            // Call ended but HANGUP is still queued: retry Classic GATT first
            // so the command is delivered over the existing HFP ACL.
            prbleLog("classic.failover.retry reason=pendingHangup")
            classicAttemptStartedAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, gen == self.attemptGen, !self.isUp else { return }
                if self.preferClassic {
                    self.scheduleClassicAttempt(after: 0.05)
                } else {
                    self.reconnect()
                }
            }
            return
        }
        preferClassic = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, gen == self.attemptGen, !self.isUp else { return }
            self.reconnect()
        }
        // If the direct reconnect does not take (address rotated), rescan.
        // In the background keep the pending connect alive instead: iOS cannot
        // return unfiltered scan results while suspended, but a pending
        // connect to the saved identifier works.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self, gen == self.attemptGen, !self.isUp, let central = self.central,
                  central.state == .poweredOn,
                  UIApplication.shared.applicationState == .active else { return }
            if let p = self.peripheral {
                if p.state == .connected || p.state == .connecting { return }
                central.cancelPeripheralConnection(p)
            }
            prbleLog("reconnect.timeout -> rescan")
            self.nextGen()
            self.peripheral = nil
            self.rxChar = nil
            self.txChar = nil
            // The saved LE identifier can be stale after a Digit reboot (its
            // BLE address changed). Drop it so the reconnect re-learns the device.
            UserDefaults.standard.removeObject(forKey: BleLink.knownPeripheralKey)
            central.stopScan()
            self.reconnect()
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral || self.peripheral == nil else {
            prbleLog("connect.failed.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        prbleLog("connect.failed error=\(error?.localizedDescription ?? "none") callActive=\(callActive) preferClassic=\(preferClassic)")
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        normalWatchdogTimer?.invalidate()
        normalWatchdogTimer = nil
        stopFastAttach()
        classicAttemptTimer?.invalidate()
        classicAttemptTimer = nil
        classicWatchdogTimer?.invalidate()
        classicWatchdogTimer = nil
        classicAttemptStartedAt = nil
        classicAttempts = 0
        self.peripheral = nil
        rxChar = nil; txChar = nil
        // Keep the saved identifier: CoreBluetooth resolves it even after the
        // LE address rotates, and it is the only reliable background reconnect
        // path. Try it again, or attach to the shared connection / scan.
        UserDefaults.standard.set(peripheral.identifier.uuidString,
                                  forKey: BleLink.knownPeripheralKey)
        if preferClassic {
            if callActive {
                prbleLog("classic.connectFailed -> retry")
                scheduleClassicAttempt(after: 1.0)
            } else {
                prbleLog("classic.connectFailed after callEnded -> fallback LE")
                fallbackToLE(reason: "classicFailed")
            }
            return
        }
        connectFailures += 1
        let delay = min(pow(2.0, Double(max(0, connectFailures - 1))), 15.0)
        prbleLog("connect.retry in \(Int(delay))s (failure \(connectFailures))")
        let gen = nextGen()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.attemptGen, !self.isUp else { return }
            self.reconnect()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BleLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        prbleLog("services error=\(error?.localizedDescription ?? "none") list=\((peripheral.services ?? []).map { $0.uuid.uuidString }.joined(separator: ","))")
        guard error == nil else { return }
        for service in peripheral.services ?? [] where service.uuid == BleLink.serviceUUID {
            peripheral.discoverCharacteristics([BleLink.rxUUID, BleLink.txUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        prbleLog("chars error=\(error?.localizedDescription ?? "none") list=\((service.characteristics ?? []).map { $0.uuid.uuidString }.joined(separator: ","))")
        guard error == nil else { return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == BleLink.rxUUID { rxChar = characteristic }
            if characteristic.uuid == BleLink.txUUID {
                txChar = characteristic
            }
        }
        guard let tx = txChar else { return }
        lastRxAt = Date()
        if tx.isNotifying {
            // Already subscribed (e.g. CoreBluetooth state restoration, or the
            // other Digit app holds the shared subscription). Do NOT force
            // CCCD 0 -> 1: when two apps share the peripheral iOS rejects the
            // disable write with "Unknown error." and the link never becomes
            // ready. The Digit keeps its subscription flag while the physical
            // connection lives, so treat the existing subscription as ready
            // and re-attest over it.
            forceResubscribe = false
            notifyRetries = 0
            notifyRetryTimer?.invalidate()
            notifyRetryTimer = nil
            delegate?.bleLink(self, ready: rxChar != nil)
            linkDidBecomeReady()
        } else {
            // The CCCD write is encrypted, so the link is only usable after iOS
            // has bonded. didUpdateNotificationStateFor reports success/error.
            peripheral.setNotifyValue(true, for: tx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // The protected CCCD makes iOS show its pairing prompt. The first
            // write fails, and the user may take a while to confirm, so keep
            // retrying for as long as the link stays connected.
            if characteristic.uuid == BleLink.txUUID {
                notifyRetries += 1
                if notifyRetries <= 5 || notifyRetries % 15 == 0 {
                    prbleLog("notify.error=\(error.localizedDescription) retry=\(notifyRetries)")
                }
                scheduleNotifyRetry()
            }
            return
        }
        guard characteristic.uuid == BleLink.txUUID else { return }
        if !characteristic.isNotifying && forceResubscribe {
            forceResubscribe = false
            if let tx = txChar { self.peripheral?.setNotifyValue(true, for: tx) }
            return
        }
        if characteristic.isNotifying {
            forceResubscribe = false
            notifyRetries = 0
            lastRxAt = Date()
            notifyRetryTimer?.invalidate()
            notifyRetryTimer = nil
            delegate?.bleLink(self, ready: rxChar != nil)
            linkDidBecomeReady()
        }
    }

    private func scheduleNotifyRetry() {
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            guard let self, let tx = self.txChar,
                  self.peripheral?.state == .connected, !tx.isNotifying else { return }
            self.peripheral?.setNotifyValue(true, for: tx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writing = false
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == BleLink.txUUID, let data = characteristic.value, !data.isEmpty else { return }
        lastRxAt = Date()
        feed(data)
    }
}
