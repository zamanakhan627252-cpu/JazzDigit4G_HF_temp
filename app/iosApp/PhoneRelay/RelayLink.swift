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
    /// Bluetooth pairing was lost; the link is doing a fresh scan/re-pair.
    func relayLinkNeedsRepair(_ link: RelayLinkManager, message: String)
}

protocol BleLinkDelegate: AnyObject {
    func bleLink(_ link: BleLink, ready: Bool)
    func bleLink(_ link: BleLink, line: String)
    func bleLinkNeedsRepair(_ link: BleLink, message: String)
}

// MARK: - Link manager

final class RelayLinkManager: NSObject, ObservableObject, BleLinkDelegate {
    static let shared = RelayLinkManager()

    /// True once the BLE service and both characteristics are discovered and
    /// TX notifications are enabled. Drives the Bluetooth status indicator.
    @Published private(set) var isReady = false

    weak var delegate: RelayLinkDelegate?
    let ble = BleLink()
    var connectedPeripheralID: String? { ble.peripheralID }
    var needsPairingRepair: Bool { ble.requiresPairingRepair }
    /// Last inbound notification (PING/PONG/STATE/ATT). The call watchdog uses
    /// this alongside the STATE timestamp so a quiet STATE stream on an
    /// otherwise live link does not force a reconnect.
    var lastInboundAt: Date { ble.lastInboundAt }

    /// Set once the Digit has verified us (we sent AUTHOK). Control commands
    /// must not be dropped while the link is momentarily down, or the call can
    /// outlive the UI (observed: HANGUP lost during a mid-call BLE blip).
    @Published private(set) var isAttested = false
    private var pendingHangup = false
    private var hangupUntilEnded = false
    private var everAttested = false
    private var skipAttestUntil: Date?
    private var hangupRetryTimer: Timer?
    private var hangupDeadline = Date.distantPast
    private var hangupLogTick = 0

    private override init() {
        super.init()
        ble.delegate = self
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

    /// Called by PhoneModel after a call ends / CallKit audio deactivates so the
    /// BLE control link is re-established immediately after SCO closes.
    func callEndedAndAudioStopped() {
        prbleLog("manager.callEndedAndAudioStopped ready=\(isReady) attested=\(isAttested) up=\(ble.isUp)")
        // After a call use the cached trusted device on the next reconnect and
        // skip the slow CHAL/ATT exchange. Keep this window armed even if the
        // link is still up now: during SCO teardown the link often drops a few
        // seconds after the call UI closes. Bounded to this call-end window.
        if everAttested {
            skipAttestUntil = Date().addingTimeInterval(120)
            prbleLog("attest.skip armed for call-end reconnect")
        }
        ble.callEndedReconnectKick()
        if isReady && !isAttested {
            beginAttestationWithRetry()
        }
    }
    func stop() {
        prbleLog("manager.stop")
        attestRetryTimer?.invalidate()
        attestRetryTimer = nil
        hangupRetryTimer?.invalidate()
        hangupRetryTimer = nil
        pendingHangup = false
        hangupUntilEnded = false
        everAttested = false
        skipAttestUntil = nil
        ble.stop()
        isReady = false
    }

    @discardableResult
    func ping() -> Bool { ble.sendLine("PING") }
    @discardableResult
    func answer() -> Bool { ble.sendLine("ANSWER") }

    /// A new outgoing call supersedes a still-retrying HANGUP from the previous
    /// call; otherwise a late retry could end the new call.
    func cancelPendingHangup() {
        hangupUntilEnded = false
        pendingHangup = false
        stopHangupRetryTimer()
    }

    @discardableResult
    func hangup() -> Bool {
        // Never gate this on attestation: the Digit accepts control frames on
        // any open link, and a stale `isAttested` flag here left a ringing GSM
        // call up after a lock-screen decline. Queue while down and keep
        // retrying until the Digit reports ENDED/IDLE.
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
        startHangupRetryTimer()
        return true
    }

    private func startHangupRetryTimer() {
        guard hangupRetryTimer == nil else { return }
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.hangupUntilEnded else {
                self.stopHangupRetryTimer()
                return
            }
            if !self.ble.isUp {
                if Date() >= self.hangupDeadline {
                    self.hangupDeadline = Date().addingTimeInterval(180)
                    prbleLog("hangup still pending (link down)")
                }
                return
            }
            if Date() >= self.hangupDeadline {
                prbleLog("hangup retry timeout")
                self.hangupUntilEnded = false
                self.pendingHangup = false
                self.stopHangupRetryTimer()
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

    /// Force a fresh LE connection when the PhoneRelay <-> Digit control path
    /// silently stops delivering frames (CoreBluetooth can keep reporting the
    /// link as connected for ~30 s while STATE/ENDED are no longer delivered).
    func forceRecycle(reason: String) {
        prbleLog("manager.forceRecycle \(reason)")
        ble.forceRecycle(reason)
    }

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
        everAttested = true
        skipAttestUntil = nil
        attestNonces.removeAll()
        flushPending()
        delegate?.relayLink(self, attestation: fields)
    }

    private func flushPending() {
        if pendingHangup, ble.sendLine("HANGUP") {
            pendingHangup = false
            prbleLog("queued HANGUP sent after ready")
            startHangupRetryTimer()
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
            if let until = skipAttestUntil, until > Date(), everAttested {
                skipAttestUntil = nil
                prbleLog("attestation skipped (call-end reconnect, cached trusted device)")
                _ = ble.sendLine("AUTHOK")
                isAttested = true
                attestNonces.removeAll()
                flushPending()
                ping()
                return
            }
            skipAttestUntil = nil
            flushPending()
            beginAttestationWithRetry()
            ping()
        }
    }

    func bleLinkNeedsRepair(_ link: BleLink, message: String) {
        delegate?.relayLinkNeedsRepair(self, message: message)
    }

    func bleLink(_ link: BleLink, line: String) {
        if line.hasPrefix("ATT ") {
            handleAttestation(line.split(separator: " ").map(String.init))
            return
        }
        if line == "PING" {
            // Any inbound packet proves the app is alive; keep the force-quit
            // watchdog notification pushed a full interval ahead.
            WatchdogNotification.shared.refresh()
            _ = ble.sendLine("PONG")
            return
        }
        if line == "STATE ENDED" || line == "STATE IDLE" {
            if hangupUntilEnded { prbleLog("hangup confirmed by \(line)") }
            hangupUntilEnded = false
            pendingHangup = false
            stopHangupRetryTimer()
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
    private var connectStartedAt: Date?
    private var fastAttachTimer: Timer?
    /// Last received notification; updated on every inbound frame.
    private(set) var lastInboundAt = Date.distantPast
    /// A failed connect used to consume the full 10 s before rescanning. The
    /// Digit accepts a valid connection in ~1 s; retry a fresh scan sooner.
    private static let connectTimeout: TimeInterval = 3.5
    private var fastReconnectTimer: Timer?
    private var fastReconnectUntil = Date.distantPast
    /// A background disconnect wakes the app for a short window. Keep retrying
    /// there with a background task instead of leaving one un-timed-out
    /// CoreBluetooth connect pending forever if it silently fails.
    private var bgReconnectTask: UIBackgroundTaskIdentifier = .invalid
    private var bgReconnectTimer: Timer?
    private var bgReconnectDeadline = Date.distantPast
    private var bgNextAttemptAt = Date.distantPast
    private var bgStuckTicks = 0
    /// Background reconnect backoff + rapid-disconnect protection.
    private var reconnectBackoffStep = 0
    private var rapidDisconnectCount = 0
    private var connectEstablishedAt = Date.distantPast
    private var forceResubscribe = false
    var requiresPairingRepair: Bool { needsRepair }
    private var lastRxAt = Date.distantPast
    /// Bumped for every new connection attempt / connection state change. All
    /// deferred reconnect/timeout work captures the generation it was scheduled
    /// under and becomes a no-op once a newer attempt exists. Without this,
    /// overlapping 4 s timers from earlier attempts cancelled fresh connections
    /// and the app could never recover after one link timeout.
    private var attemptGen = 0
    private var connectTimeouts = 0
    private var connectFailures = 0
    private var needsRepair = false
    private var repairAttempts = 0
    private var lastCentralState: CBManagerState = .unknown

    @discardableResult
    private func nextGen() -> Int {
        attemptGen += 1
        return attemptGen
    }

    /// A line may only be sent on an encrypted link: the CCCD write is protected,
    /// so `isNotifying` means iOS has paired (bonded) with the Digit.
    var isUp: Bool {
        peripheral?.state == .connected && rxChar != nil && (txChar?.isNotifying ?? false)
    }

    /// Identifier of the currently tracked peripheral (for per-pairing prompts).
    var peripheralID: String? { peripheral?.identifier.uuidString }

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
        if needsRepair {
            // Pairing was removed while we were away: run the fresh discovery/
            // re-pair flow immediately now that the app is foregrounded. A
            // background wake cannot scan for this name-only advertiser.
            guard UIApplication.shared.applicationState == .active else {
                prbleLog("pairing.repair skip in background")
                return
            }
            repairAttempts = 0
            prbleLog("pairing.repair foreground retry")
            connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
            stopFastAttach()
            stopFastReconnect()
            central?.stopScan()
            beginScan()
            return
        }
        // Returning to the foreground after a suspension: always retry at once
        // instead of inheriting a long background backoff.
        if UIApplication.shared.applicationState == .active {
            reconnectBackoffStep = 0
            rapidDisconnectCount = 0
        }
        connectFailures = 0
        connectTimeouts = 0
        if isUp {
            // Foreground return after a long suspension: the Digit's idle
            // watchdog may have cleared its attested flag while the physical
            // link stayed up. Re-attest immediately instead of waiting up to
            // 20 s for the heartbeat timer.
            if Date().timeIntervalSince(lastRxAt) > 15 { recoverStaleLink() }
            return
        }
        // Do not cancel a fresh pending connect just because SwiftUI/AppDelegate
        // calls start() twice during launch: that used to invalidate the connect
        // watchdog before it could fire. Older stuck attempts are still reset.
        if let p = peripheral, p.state == .connecting,
           let started = connectStartedAt,
           Date().timeIntervalSince(started) < BleLink.connectTimeout {
            beginBackgroundReconnectWindow()
            return
        }
        nextGen()
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        connectStartedAt = nil
        stopFastAttach()
        central?.stopScan()
        if let p = peripheral, p.state != .connected {
            peripheral = nil
            rxChar = nil
            txChar = nil
            central?.cancelPeripheralConnection(p)
        }
        reconnect()
        beginBackgroundReconnectWindow()
    }

    private func recoverStaleLink() {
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

    /// Cancel the current GATT connection so CoreBluetooth's didDisconnect path
    /// reconnects immediately instead of waiting for its supervision timeout.
    func forceRecycle(_ reason: String) {
        prbleLog("link.forceRecycle \(reason) up=\(isUp) periph=\(peripheral?.state.rawValue ?? -1)")
        lastRxAt = Date()
        if let p = peripheral, p.state == .connected || p.state == .connecting {
            central?.cancelPeripheralConnection(p)
            return
        }
        if peripheral == nil { reconnect() }
    }

    func start() {
        prbleLog("ble.start existing=\(central == nil ? "no" : "yes")")
        guard central == nil else {
            if central?.state == .poweredOn, !isUp {
                if let p = peripheral, p.state == .connecting,
                   let started = connectStartedAt,
                   Date().timeIntervalSince(started) < BleLink.connectTimeout { return }
                appActivated()
            }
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
        let hb = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Repair is driven explicitly by foreground activation / Bluetooth
            // state changes, never by the idle heartbeat.
            if self.needsRepair { return }
            if self.isUp {
                // The Digit sends PING every ~8 s. If nothing arrived for 15 s
                // the physical link may still be up while the daemon dropped
                // its logical state (watchdog/restart): re-attest instead of
                // waiting for the 1-minute "not connected" notification.
                if Date().timeIntervalSince(self.lastRxAt) > 15 {
                    self.recoverStaleLink()
                } else {
                    _ = self.sendLine("PING")
                }
                return
            }
            // A pending CoreBluetooth connect can sit in .connecting forever
            // if iOS drops the completion callback (or another app holds the
            // shared link). Bound it with a watchdog.
            if let p = self.peripheral, p.state == .connecting {
                if let started = self.connectStartedAt,
                   Date().timeIntervalSince(started) > BleLink.connectTimeout {
                    self.connectAttemptTimedOut(gen: self.attemptGen)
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
        RunLoop.main.add(hb, forMode: .common)
        heartbeat = hb
    }

    func stop() {
        nextGen()
        needsRepair = false
        repairAttempts = 0
        lastCentralState = .unknown
        heartbeat?.invalidate(); heartbeat = nil
        notifyRetryTimer?.invalidate(); notifyRetryTimer = nil
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        connectStartedAt = nil
        fastAttachTimer?.invalidate(); fastAttachTimer = nil
        stopFastReconnect()
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        peripheral = nil; rxChar = nil; txChar = nil
        txQueue.removeAll(); writing = false; rxBuffer.removeAll()
        central?.stopScan()
    }

    /// Called when a call ends or its audio session tears down. iOS often drops
    /// LE during SCO; once SCO closes we want the control link back immediately
    /// (target < 1 s) instead of waiting for the 20 s heartbeat.
    func callEndedReconnectKick() {
        guard let central, central.state == .poweredOn else { return }
        // SCO teardown can drop the link several seconds after the call UI
        // closes. Keep the fast (100 ms) reconnect loop armed for a window so
        // a later drop still reconnects immediately instead of going through
        // the slow normal scan/timeout path.
        fastReconnectUntil = Date().addingTimeInterval(30)
        prbleLog("callEndedKick isUp=\(isUp) periph=\(peripheral?.state.rawValue ?? -1)")
        if isUp {
            if Date().timeIntervalSince(lastRxAt) > 5 { recoverStaleLink() }
            startFastReconnectTimer()
            return
        }
        // An existing scan started during the call may be suppressed by 2.4 GHz
        // coexistence and stop delivering discoveries even after SCO closes.
        // Restart it fresh when the call ends.
        central.stopScan()
        // A call can end while an earlier reconnect is still stuck in
        // .connecting; cancel that stale handle so the link comes back now.
        if resetStaleConnectingIfNeeded(maxAge: 0.0) {
            startFastReconnectTimer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, !self.isUp else { return }
                if UIApplication.shared.applicationState == .active {
                    self.beginScan()
                } else if !self.connectKnown() {
                    self.beginScan()
                }
            }
            return
        }
        if attachToConnected() {
            startFastReconnectTimer()
            return
        }
        if let p = peripheral {
            if p.state == .disconnected {
                connect(p)
            }
        } else if UIApplication.shared.applicationState == .active {
            beginScan()
        } else if !connectKnown() {
            _ = attachToConnected()
            beginScan()
        }
        startFastReconnectTimer()
    }

    private func startFastReconnectTimer() {
        fastReconnectTimer?.invalidate()
        var ticks = 0
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard Date() < self.fastReconnectUntil else {
                self.stopFastReconnect()
                return
            }
            // Stay armed while the link is up: a post-call SCO teardown can
            // disconnect it a few seconds later, inside this window.
            if self.isUp { return }
            if self.attachToConnected() {
                self.stopFastReconnect()
                return
            }
            ticks += 1
            if let p = self.peripheral {
                if p.state == .disconnected {
                    self.central?.connect(p, options: nil)
                } else if p.state == .connecting {
                    _ = self.resetStaleConnectingIfNeeded(maxAge: 1.5)
                }
            } else if UIApplication.shared.applicationState == .active {
                // Refresh the scan ~once a second: iOS can keep an old scan
                // "active" without delivering results after an audio transition.
                if ticks % 10 == 0 { self.central?.stopScan() }
                self.beginScan()
            } else if self.connectKnown() {
                // connect.begin logged
            } else {
                self.beginScan()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fastReconnectTimer = timer
    }

    private func stopFastReconnect() {
        fastReconnectTimer?.invalidate()
        fastReconnectTimer = nil
    }

    private func nextBackgroundBackoffDelay() -> TimeInterval {
        let delays: [TimeInterval] = [2, 4, 8, 16, 30]
        let idx = min(reconnectBackoffStep, delays.count - 1)
        reconnectBackoffStep = min(reconnectBackoffStep + 1, delays.count - 1)
        return delays[idx]
    }

    private func ensureBackgroundReconnectWindow() {
        guard UIApplication.shared.applicationState != .active else { return }
        guard !needsRepair else { return }
        if bgReconnectTask == .invalid {
            bgReconnectDeadline = Date().addingTimeInterval(28)
            bgReconnectTask = UIApplication.shared.beginBackgroundTask(withName: "PhoneRelay BLE reconnect") { [weak self] in
                self?.endBackgroundReconnectWindow(expired: true)
            }
            prbleLog("bg.reconnect window start")
            bgStuckTicks = 0
        }
        if bgReconnectTimer == nil {
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.backgroundReconnectTick()
            }
            RunLoop.main.add(timer, forMode: .common)
            bgReconnectTimer = timer
        }
    }

    /// Schedule ONE background reconnect attempt after the current backoff
    /// delay. Never called synchronously from didDisconnect/didFailToConnect.
    private func scheduleBackgroundRetry(reason: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        guard !needsRepair else { return }
        let delay = nextBackgroundBackoffDelay()
        bgNextAttemptAt = Date().addingTimeInterval(delay)
        prbleLog("bg.retry in \(Int(delay))s step=\(reconnectBackoffStep) (\(reason))")
        ensureBackgroundReconnectWindow()
    }

    /// Used by wake/start paths that already want an immediate attempt (BG
    /// refresh or restored central); subsequent failures use the backoff path.
    private func beginBackgroundReconnectWindow() {
        guard UIApplication.shared.applicationState != .active else { return }
        guard !needsRepair else { return }
        bgNextAttemptAt = Date().addingTimeInterval(1.0)
        ensureBackgroundReconnectWindow()
        backgroundReconnectTick()
    }

    private func backgroundReconnectTick() {
        if UIApplication.shared.applicationState == .active {
            endBackgroundReconnectWindow(expired: false)
            return
        }
        if isUp {
            endBackgroundReconnectWindow(expired: false)
            return
        }
        if needsRepair {
            endBackgroundReconnectWindow(expired: false)
            return
        }
        if Date() >= bgReconnectDeadline {
            endBackgroundReconnectWindow(expired: true)
            return
        }
        guard Date() >= bgNextAttemptAt else { return }
        if let p = peripheral {
            if p.state == .connecting {
                bgStuckTicks = 0
                let age = connectStartedAt.map { Date().timeIntervalSince($0) } ?? 99
                if age > BleLink.connectTimeout {
                    prbleLog("bg.retry stale connect age=\(String(format: "%.1f", age))")
                    nextGen()
                    connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
                    connectStartedAt = nil
                    stopFastAttach()
                    peripheral = nil; rxChar = nil; txChar = nil
                    central?.cancelPeripheralConnection(p)
                    scheduleBackgroundRetry(reason: "stale-connect")
                }
            } else if p.state == .disconnected {
                bgStuckTicks = 0
                connectStartedAt = Date()
                central?.connect(p, options: nil)
                bgNextAttemptAt = Date().addingTimeInterval(BleLink.connectTimeout + 1.0)
            } else if p.state == .connected {
                // GATT connected but subscription/notification still not up:
                // re-drive discovery/CCCD, and if it stays stuck replace the
                // handle instead of sitting idle until the window expires.
                bgStuckTicks += 1
                if rxChar == nil || txChar == nil {
                    p.discoverServices([BleLink.serviceUUID])
                } else if let tx = txChar, !tx.isNotifying {
                    p.setNotifyValue(true, for: tx)
                }
                if bgStuckTicks >= 3 {
                    prbleLog("bg.retry connected-not-ready -> fresh connect")
                    nextGen()
                    connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
                    connectStartedAt = nil
                    stopFastAttach()
                    notifyRetryTimer?.invalidate(); notifyRetryTimer = nil
                    peripheral = nil; rxChar = nil; txChar = nil
                    central?.cancelPeripheralConnection(p)
                    scheduleBackgroundRetry(reason: "connected-not-ready")
                } else {
                    bgNextAttemptAt = Date().addingTimeInterval(1.0)
                }
            }
            return
        }
        bgStuckTicks = 0
        if attachToConnected() {
            bgNextAttemptAt = Date().addingTimeInterval(1.0)
            return
        }
        if connectKnown() {
            bgNextAttemptAt = Date().addingTimeInterval(BleLink.connectTimeout + 1.0)
            return
        }
        // No cached peripheral (or it was forgotten for repair): do not spin.
        bgNextAttemptAt = bgReconnectDeadline
    }

    private func endBackgroundReconnectWindow(expired: Bool) {
        bgReconnectTimer?.invalidate()
        bgReconnectTimer = nil
        if bgReconnectTask != .invalid {
            let task = bgReconnectTask
            bgReconnectTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
        guard expired else { return }
        prbleLog("bg.reconnect window expired up=\(isUp)")
        bgStuckTicks = 0
        if !isUp && !needsRepair && UIApplication.shared.applicationState != .active {
            // Drop a stuck connected-but-not-notifying handle so a fresh
            // pending connect is armed before the app suspends.
            if let p = peripheral, p.state == .connected {
                nextGen()
                connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
                stopFastAttach()
                notifyRetryTimer?.invalidate(); notifyRetryTimer = nil
                peripheral = nil; rxChar = nil; txChar = nil
                central?.cancelPeripheralConnection(p)
            }
            // Keep a pending connect armed for CoreBluetooth wake/restoration
            // and ask the system to wake us later for another retry.
            if peripheral == nil { _ = connectKnown() }
            PhoneRelayAppDelegate.scheduleBleRefresh()
        }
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
            // reports this handle connected. Returning true for a stale
            // .connecting handle blocked reconnect after a call ended.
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
        stopFastAttach()
        let gen = nextGen()
        peripheral = p
        p.delegate = self
        rxChar = nil; txChar = nil
        connectStartedAt = Date()
        if p.state != .connected {
            central?.connect(p, options: nil)
        }
        // In the background leave the CoreBluetooth connect request pending:
        // iOS can complete it and wake the app via state restoration when the
        // Digit comes back in range. Only the foreground arms a connect timeout.
        if UIApplication.shared.applicationState == .active {
            let timeout = BleLink.connectTimeout
            let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
                self?.connectAttemptTimedOut(gen: gen)
            }
            RunLoop.main.add(timer, forMode: .common)
            connectTimeoutTimer = timer
            startFastAttach(gen: gen)
        } else {
            prbleLog("connect.pending in background")
        }
    }

    private func resetStaleConnectingIfNeeded(maxAge: TimeInterval) -> Bool {
        guard let p = peripheral, p.state == .connecting else { return false }
        if let started = connectStartedAt, Date().timeIntervalSince(started) < maxAge {
            return false
        }
        let age = connectStartedAt.map { String(format: "%.1f", Date().timeIntervalSince($0)) } ?? "nil"
        prbleLog("connect.staleReset id=\(p.identifier.uuidString) age=\(age)")
        nextGen()
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectStartedAt = nil
        stopFastAttach()
        peripheral = nil
        rxChar = nil
        txChar = nil
        central?.cancelPeripheralConnection(p)
        return true
    }

    private func connectAttemptTimedOut(gen: Int) {
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        guard gen == attemptGen, !isUp else { return }
        guard UIApplication.shared.applicationState == .active else {
            prbleLog("connect.pending kept alive in background")
            scheduleBackgroundRetry(reason: "connect-timeout")
            return
        }
        guard let p = peripheral, p.state == .connecting else { return }
        if attachToConnected() { return }
        connectTimeouts += 1
        let delay = min(pow(2.0, Double(max(0, connectTimeouts - 1))), 15.0)
        prbleLog("connect.timeout n=\(connectTimeouts) -> retry in \(Int(delay))s")
        nextGen()
        peripheral = nil
        rxChar = nil
        txChar = nil
        connectStartedAt = nil
        central?.cancelPeripheralConnection(p)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.isUp else { return }
            self.reconnect()
        }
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
    private func isPeerRemovedPairingError(_ error: Error?) -> Bool {
        guard let ns = error as NSError? else { return false }
        return ns.domain == CBErrorDomain &&
            ns.code == CBError.Code.peerRemovedPairingInformation.rawValue
    }

    private func isEncryptionFailure(_ error: Error?) -> Bool {
        guard let ns = error as NSError? else { return false }
        if ns.domain == CBErrorDomain &&
            ns.code == CBError.Code.encryptionTimedOut.rawValue { return true }
        let msg = ns.localizedDescription.lowercased()
        return msg.contains("failed to encrypt") || msg.contains("pairing information")
    }

    /// iOS reports peerRemovedPairingInformation when the Digit no longer has
    /// the BLE bond. Retrying the cached peripheral can never succeed: drop the
    /// stale GATT state, forget the cached identifier, and do a fresh scan so a
    /// new bonding exchange can happen.
    private func beginPairingRepair(_ context: String) {
        repairAttempts += 1
        prbleLog("pairing.lost context=\(context) attempt=\(repairAttempts)")
        needsRepair = true
        nextGen()
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        connectStartedAt = nil
        stopFastAttach()
        stopFastReconnect()
        notifyRetryTimer?.invalidate(); notifyRetryTimer = nil
        endBackgroundReconnectWindow(expired: false)
        bgNextAttemptAt = Date.distantPast
        connectEstablishedAt = Date.distantPast
        rapidDisconnectCount = 0
        reconnectBackoffStep = 0
        if let p = peripheral {
            peripheral = nil
            rxChar = nil
            txChar = nil
            central?.cancelPeripheralConnection(p)
        }
        UserDefaults.standard.removeObject(forKey: BleLink.knownPeripheralKey)
        delegate?.bleLink(self, ready: false)
        if repairAttempts > 2 {
            prbleLog("pairing.repair exhausted -> waiting for user Bluetooth toggle/foreground")
            delegate?.bleLinkNeedsRepair(
                self,
                message: "Bluetooth pairing was reset. Turn iPhone Bluetooth off/on, then return to PhoneRelay."
            )
            return
        }
        delegate?.bleLinkNeedsRepair(self, message: "Bluetooth pairing was reset. Re-pairing with Digit...")
        // Reuse the existing CBCentralManager: creating a second central from
        // inside a CoreBluetooth callback reports state=unsupported on iOS 27.
        if UIApplication.shared.applicationState == .active {
            central?.stopScan()
            beginScan()
        } else {
            delegate?.bleLinkNeedsRepair(self, message: "Bluetooth pairing was reset. Open PhoneRelay to re-pair.")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // CoreBluetooth can invoke this during CBCentralManager init, before
        // start() has stored the instance; keep a reference so reconnect()
        // works immediately on the state-restoration launch path.
        if self.central == nil { self.central = central }
        prbleLog("central.state=\(central.state.rawValue)")
        let prev = lastCentralState
        lastCentralState = central.state
        switch central.state {
        case .poweredOn:
            if needsRepair {
                if prev == .poweredOff || prev == .unauthorized {
                    repairAttempts = 0
                }
                if UIApplication.shared.applicationState == .active {
                    central.stopScan()
                    prbleLog("pairing.repair scan fresh")
                    beginScan()
                } else {
                    delegate?.bleLinkNeedsRepair(
                        self,
                        message: "Bluetooth pairing was reset. Open PhoneRelay to re-pair."
                    )
                }
                return
            }
            reconnect()
            beginBackgroundReconnectWindow()
        case .poweredOff, .unauthorized, .unsupported:
            delegate?.bleLink(self, ready: false)
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if self.central == nil { self.central = central }
        if needsRepair {
            prbleLog("restore.ignored during pairing repair")
            return
        }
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
        prbleLog("connected id=\(peripheral.identifier.uuidString)")
        connectTimeouts = 0
        connectFailures = 0
        connectStartedAt = nil
        connectEstablishedAt = Date()
        let gen = nextGen()
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        stopFastAttach()
        stopFastReconnect()
        lastRxAt = Date()
        writing = false
        notifyRetries = 0
        txQueue.removeAll()
        peripheral.discoverServices([BleLink.serviceUUID])
        // Bound service/characteristic discovery: a connected handle with no
        // GATT session used to sit silently as well.
        let timer = Timer(timeInterval: 30.0, repeats: false) { [weak self] _ in
            guard let self, gen == self.attemptGen, !self.isUp,
                  let p = self.peripheral, p.state == .connected else { return }
            prbleLog("setup.timeout -> reconnect")
            self.nextGen()
            self.peripheral = nil
            self.rxChar = nil
            self.txChar = nil
            self.connectTimeoutTimer = nil
            self.connectStartedAt = nil
            self.central?.cancelPeripheralConnection(p)
            if UIApplication.shared.applicationState != .active {
                self.scheduleBackgroundRetry(reason: "setup-timeout")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self, !self.isUp else { return }
                    self.reconnect()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        connectTimeoutTimer = timer
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // A cancelled attempt that we already replaced fires its disconnect
        // callback late; never let it tear down or re-loop the current attempt.
        guard self.peripheral === peripheral else {
            prbleLog("disconnect.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        if isPeerRemovedPairingError(error) {
            beginPairingRepair("disconnect-pairing-removed")
            return
        }
        if isEncryptionFailure(error) {
            beginPairingRepair("disconnect-encryption-failed")
            return
        }
        let lived = Date().timeIntervalSince(connectEstablishedAt)
        connectEstablishedAt = Date.distantPast
        if lived > 60.0 {
            reconnectBackoffStep = 0
            rapidDisconnectCount = 0
        } else if lived < 2.0 {
            rapidDisconnectCount += 1
        } else {
            rapidDisconnectCount = 0
        }
        if rapidDisconnectCount >= 3 {
            prbleLog("rapid disconnect storm (\(rapidDisconnectCount) in <2s) -> stop and require repair")
            beginPairingRepair("rapid-disconnect-storm")
            return
        }
        prbleLog("disconnected error=\(error?.localizedDescription ?? "none")")
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectStartedAt = nil
        stopFastAttach()
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        rxChar = nil; txChar = nil
        writing = false
        txQueue.removeAll()
        rxBuffer.removeAll()
        self.peripheral = nil
        delegate?.bleLink(self, ready: false)
        let gen = nextGen()
        if UIApplication.shared.applicationState == .active {
            if Date() < fastReconnectUntil {
                prbleLog("disconnect in fast window -> fast reconnect")
                startFastReconnectTimer()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, gen == self.attemptGen, !self.isUp else { return }
                self.reconnect()
            }
        } else {
            // Background: back off instead of reconnecting in a tight loop.
            // The timer callback schedules a single pending connect.
            scheduleBackgroundRetry(reason: "disconnect")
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
        guard self.peripheral === peripheral else {
            prbleLog("connect.failed.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        prbleLog("connect.failed error=\(error?.localizedDescription ?? "none")")
        if isPeerRemovedPairingError(error) {
            beginPairingRepair("connect-failed-pairing-removed")
            return
        }
        if isEncryptionFailure(error) {
            beginPairingRepair("connect-failed-encryption")
            return
        }
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectStartedAt = nil
        stopFastAttach()
        self.peripheral = nil
        rxChar = nil; txChar = nil
        // Keep the saved identifier: CoreBluetooth resolves it even after the
        // LE address rotates, and it is the only reliable background reconnect
        // path. Try it again, or attach to the shared connection / scan.
        UserDefaults.standard.set(peripheral.identifier.uuidString,
                                  forKey: BleLink.knownPeripheralKey)
        connectFailures += 1
        // In the background, keep a connect request pending so CoreBluetooth
        // can wake the app when the Digit returns in range (a suspended app's
        // retry timer otherwise never fires).
        if UIApplication.shared.applicationState != .active {
            prbleLog("connect.pending retry in background (failure \(connectFailures))")
            scheduleBackgroundRetry(reason: "connect-failed")
            return
        }
        if Date() < fastReconnectUntil {
            startFastReconnectTimer()
            return
        }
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
            stopFastReconnect()
            connectTimeoutTimer?.invalidate()
            connectTimeoutTimer = nil
            connectStartedAt = nil
            delegate?.bleLink(self, ready: rxChar != nil)
        } else {
            // The CCCD write is encrypted, so the link is only usable after iOS
            // has bonded. didUpdateNotificationStateFor reports success/error.
            peripheral.setNotifyValue(true, for: tx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            if isPeerRemovedPairingError(error) {
                beginPairingRepair("cccd-pairing-removed")
                return
            }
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
            if needsRepair { prbleLog("pairing.repair success") }
            endBackgroundReconnectWindow(expired: false)
            needsRepair = false
            repairAttempts = 0
            forceResubscribe = false
            notifyRetries = 0
            lastRxAt = Date()
            notifyRetryTimer?.invalidate()
            notifyRetryTimer = nil
            stopFastReconnect()
            connectTimeoutTimer?.invalidate()
            connectTimeoutTimer = nil
            connectStartedAt = nil
            delegate?.bleLink(self, ready: rxChar != nil)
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
        lastInboundAt = lastRxAt
        feed(data)
    }
}
