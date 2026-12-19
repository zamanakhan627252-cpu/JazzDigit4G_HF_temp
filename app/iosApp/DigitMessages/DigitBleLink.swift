import Foundation
import CoreBluetooth
import CryptoKit
import UIKit

private let dmLogURL: URL? = {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("DigitMessages-link.log")
}()

func dmLog(_ message: String) {
    NSLog("DM %@", message)
    guard let url = dmLogURL else { return }
    let line = Data("\(Int(Date().timeIntervalSince1970)) \(message)\n".utf8)
    if let fh = try? FileHandle(forWritingTo: url) {
        fh.seekToEndOfFile()
        fh.write(line)
        try? fh.close()
    } else {
        try? line.write(to: url, options: .atomic)
    }
}

protocol DigitBleLinkDelegate: AnyObject {
    /// GATT service + characteristics discovered; the link can carry frames.
    func digitLink(_ link: DigitBleLink, ready: Bool)
    /// One newline-terminated protocol line from the Digit.
    func digitLink(_ link: DigitBleLink, line: String)
    /// The Digit proved its Ed25519 identity (or the session dropped).
    func digitLink(_ link: DigitBleLink, attested: Bool)
}

/// Minimal BLE client for the Digit's PhoneRelay GATT service.
///
/// This is deliberately separate from the dialer app: only the pieces the SMS
/// companion needs (connect, attest, send/receive lines) are here.
final class DigitBleLink: NSObject {
    static let serviceUUID = CBUUID(string: "FB1E0010-54AA-431B-9D41-0229931C5475")
    static let rxUUID      = CBUUID(string: "FB1E0011-54AA-431B-9D41-0229931C5475")
    static let txUUID      = CBUUID(string: "FB1E0012-54AA-431B-9D41-0229931C5475")
    /// 16-bit wake UUID the Digit advertises briefly after a call ends (and
    /// normally alongside its name). Background scans MUST be filtered on a
    /// service UUID on iOS, so this lets a suspended app wake and re-attach.
    static let wakeServiceUUID = CBUUID(string: "FEF0")

    /// The Digit advertises its name (and the wake UUID). Discovery matches by
    /// name, wake UUID, or the saved CoreBluetooth identifier.
    static let deviceName = "Digit4G-Relay"

    private static let restoreKey = "com.labnexus.digitmessages.central"
    private static let knownKey   = "com.labnexus.digitmessages.peripheral"
    private static let chunk = 18
    /// 2-byte chunk tag (0xFF 'M'): lets the Digit daemon keep PhoneRelay and
    /// DigitMessages RX streams separate on the shared GATT connection.
    private static let chunkTag: [UInt8] = [0xFF, 0x4D]

    /// The Digit's provisioned Ed25519 public key (base64).
    private let trustedDeviceKeys: Set<String> = [
        "SOjAOe8vipavmZ6qRPZQfXlwauvwEeP/SC1nIbT/RJI="
    ]

    weak var delegate: DigitBleLinkDelegate?

    /// Supplied by the store: while any system call is active the companion
    /// must not hold/restore a GATT session (the Digit's LE controller cannot
    /// survive iOS voice-prioritized LE timing during HFP/SCO).
    var isCallActive: (() -> Bool)?
    private var callActive: Bool { isCallActive?() ?? false }

    private(set) var isAttested = false
    /// True while this central manager is connected, connecting or scanning.
    var isActive: Bool {
        if central?.isScanning == true { return true }
        guard let p = peripheral else { return false }
        return p.state == .connected || p.state == .connecting
    }
    /// A line may only be sent on an encrypted link: the CCCD write is protected,
    /// so `isNotifying` means iOS has paired (bonded) with the Digit.
    var isUp: Bool {
        peripheral?.state == .connected && rxChar != nil && (txChar?.isNotifying ?? false)
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?   // phone -> Digit (write)
    private var txChar: CBCharacteristic?   // Digit -> phone (notify)

    private var txQueue: [Data] = []
    private var writing = false
    private var lastWriteAt = Date.distantPast
    private var rxBuffer = Data()
    private var heartbeat: Timer?
    private var userStopped = false
    /// Released for an active call, but NOT user-stopped: a filtered wake scan
    /// stays armed and the link resumes as soon as the Digit is discovered.
    private var pausedForCall = false
    /// Time of the last scan-result wake. A queued CXCallObserver end callback
    /// often arrives right after it; start() must not reset that connection.
    private var lastWakeResumeAt = Date.distantPast
    private var notifyRetries = 0
    private var notifyRetryTimer: Timer?
    private var connectTimeoutTimer: Timer?
    private var connectWatchdogTimer: Timer?
    private var connectStuckCount = 0
    private var fastAttachTimer: Timer?
    private var forceResubscribe = false
    /// True only after iOS confirmed this connection's encrypted CCCD write
    /// (or a notification arrived on it). CoreBluetooth can report
    /// `tx.isNotifying == true` after a failed CCCD write / state restoration,
    /// even though the Digit still has g_ble_notify=0 and ignores RX.
    private var subscriptionConfirmed = false
    private var verifySubscriptionTimer: Timer?
    private var resubscribeRetries = 0
    private var lastConnectionResetAt = Date.distantPast
    private var lastRxAt = Date.distantPast
    private var attestNonces: [Data] = []
    private var lastChalAt = Date.distantPast
    private var attestRetryTimer: Timer?
    /// Generation of the current connection attempt; stale timers from earlier
    /// attempts become no-ops instead of cancelling fresh connections.
    private var attemptGen = 0
    private var connectTimeouts = 0
    private var connectFailures = 0

    @discardableResult
    private func nextGen() -> Int {
        attemptGen += 1
        return attemptGen
    }

    // MARK: lifecycle

    func start() {
        if callActive {
            dmLog("ble.start skipped (call active) -> pause scan")
            pauseForCall()
            return
        }
        userStopped = false
        pausedForCall = false
        let wakeResumeRecent = Date().timeIntervalSince(lastWakeResumeAt) < 5
        dmLog("ble.start existing=\(central == nil ? "no" : "yes") wakeRecent=\(wakeResumeRecent)")
        if central == nil {
            central = CBCentralManager(
                delegate: self,
                queue: .main,
                options: [CBCentralManagerOptionRestoreIdentifierKey: DigitBleLink.restoreKey]
            )
        } else if let central, central.state == .poweredOn {
            // A restored peripheral can claim isNotifying=true although the CCCD
            // write never succeeded (or pairing failed while backgrounded). The
            // encrypted disable write is rejected without a pairing prompt, so a
            // fresh physical connection is the only way to get a real subscribe.
            if !wakeResumeRecent, !subscriptionConfirmed, let p = peripheral, p.state == .connected,
               txChar?.isNotifying == true || notifyRetries >= 3 {
                resetConnectionForPairing(reason: "foreground")
                return
            }
            if isUp {
                // Foreground return: re-attest immediately if the Digit's idle
                // watchdog dropped its logical state while the link stayed up.
                if Date().timeIntervalSince(lastRxAt) > 15 { recoverStaleLink() }
            } else if wakeResumeRecent {
                // The wake scan already started attaching/connecting. Do not
                // cancel it; the normal delegate callbacks will finish it.
                dmLog("ble.start keep wake-resume connection state=\(peripheral?.state.rawValue ?? -1)")
            } else {
                // Foreground return: an unfiltered scan started while backgrounded
                // can stay "isScanning" without delivering results. Stop it and
                // retry known/scan so the Digit link comes back immediately.
                nextGen()
                connectTimeoutTimer?.invalidate()
                connectTimeoutTimer = nil
                stopFastAttach()
                central.stopScan()
                if let p = peripheral, p.state != .connected {
                    peripheral = nil
                    rxChar = nil
                    txChar = nil
                    central.cancelPeripheralConnection(p)
                }
                reconnect()
            }
        }
        if heartbeat == nil {
            heartbeat = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
                guard let self, !self.userStopped, !self.callActive else { return }
                if self.isUp {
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
                // Recover: saved identifier, an already-connected peripheral, then a scan.
                self.reconnect()
            }
        }
        if central?.state == .poweredOn, central?.isScanning != true, !isUp, !wakeResumeRecent {
            reconnect()
        }
    }

    func stop() {
        stop(pauseScan: false)
    }

    /// Release the GATT session for the duration of a call without tearing
    /// down the central manager. A low-power background scan keeps the
    /// bluetooth-central execution context available so the CallObserver can
    /// resume the link immediately when the call ends.
    func pauseForCall() {
        stop(pauseScan: true)
    }

    private func stop(pauseScan: Bool) {
        userStopped = !pauseScan
        pausedForCall = pauseScan
        nextGen()
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectWatchdogTimer?.invalidate()
        connectWatchdogTimer = nil
        fastAttachTimer?.invalidate()
        fastAttachTimer = nil
        verifySubscriptionTimer?.invalidate()
        verifySubscriptionTimer = nil
        subscriptionConfirmed = false
        forceResubscribe = false
        attestRetryTimer?.invalidate()
        attestRetryTimer = nil
        attestNonces.removeAll()
        heartbeat?.invalidate()
        heartbeat = nil
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        peripheral = nil
        rxChar = nil
        txChar = nil
        txQueue.removeAll()
        writing = false
        rxBuffer.removeAll()
        isAttested = false
        central?.stopScan()
        if pauseScan, let central, central.state == .poweredOn {
            // Filtered service-UUID scan is the only background-safe scan.
            // The Digit advertises FEF0 shortly after a call ends so this
            // suspended app can wake and attach to the existing shared link.
            central.scanForPeripherals(withServices: [DigitBleLink.wakeServiceUUID], options: nil)
            dmLog("pause.scan started (wake UUID)")
        }
        delegate?.digitLink(self, ready: false)
    }

    // MARK: connect

    /// Connect to the saved peripheral id, attach to a peripheral already
    /// connected by another app on this iPhone, or fall back to scanning.
    ///
    /// The last case matters when PhoneRelay already holds the shared link:
    /// the Digit stops advertising, and after a Digit reboot (new LE address)
    /// our saved id is stale, so neither the saved id nor a scan can reach it.
    /// `retrieveConnectedPeripherals` hands us the live CBPeripheral instead.
    private func reconnect() {
        guard !userStopped, !pausedForCall, !callActive else { return }
        guard let central, central.state == .poweredOn else {
            dmLog("reconnect.skip")
            return
        }
        if let p = peripheral, p.state == .connected {
            if rxChar == nil || txChar == nil { p.discoverServices([DigitBleLink.serviceUUID]) }
            return
        }
        // A system-level shared link may exist while our handle is stuck in
        // .connecting (or restored stale). Attach to it before scanning.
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
        // Foreground: scan and connect to the fresh peripheral instead of the
        // saved identifier (which can be stale after a Digit reboot/address
        // change). Background keeps the saved identifier because iOS forbids
        // unfiltered scans there.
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
        guard !userStopped, !pausedForCall, !callActive else { return false }
        guard let central, central.state == .poweredOn, peripheral == nil else { return false }
        guard let idStr = UserDefaults.standard.string(forKey: DigitBleLink.knownKey),
              let id = UUID(uuidString: idStr),
              let p = central.retrievePeripherals(withIdentifiers: [id]).first else { return false }
        dmLog("connect.known id=\(id.uuidString)")
        peripheral = p
        p.delegate = self
        if p.state == .connected {
            p.discoverServices([DigitBleLink.serviceUUID])
        } else {
            connect(p)
        }
        return true
    }

    private func recoverStaleLink() {
        dmLog("link.stale -> reattest")
        lastRxAt = Date()
        guard let p = peripheral, p.state == .connected, let tx = txChar else {
            reconnect()
            return
        }
        if !subscriptionConfirmed {
            // A restored/phantom subscription: the daemon never got a valid
            // CCCD write, so reattestation cannot work. Drop the physical link
            // once and let the fresh connection perform a real CCCD write.
            resetConnectionForPairing(reason: "stale unconfirmed")
            return
        }
        // Re-attest over the existing subscription (CCCD 0 -> 1 is rejected by
        // iOS while the other Digit app holds the shared link).
        forceResubscribe = false
        delegate?.digitLink(self, ready: false)
        delegate?.digitLink(self, ready: true)
    }

    private func forceResubscribeNow() {
        guard let p = peripheral, p.state == .connected, let tx = txChar else { return }
        verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
        forceResubscribe = true
        if tx.isNotifying {
            dmLog("cccd.resubscribe")
            p.setNotifyValue(false, for: tx)
        } else {
            p.setNotifyValue(true, for: tx)
        }
    }

    /// Drop a stuck physical link once (rate-limited, foreground only) so the
    /// fresh connection gets a clean CoreBluetooth notification state and can
    /// write the encrypted CCCD / trigger the pairing prompt. This is NOT the
    /// old 4 s connect-attempt cancel loop; it only runs when a connected link
    /// has no confirmed subscription/attestation, or after a pairing attempt
    /// timed out (~32 s).
    private func resetConnectionForPairing(reason: String) {
        guard UIApplication.shared.applicationState == .active else { return }
        guard let p = peripheral, p.state == .connected || p.state == .connecting else { return }
        let now = Date()
        guard now.timeIntervalSince(lastConnectionResetAt) > 20 else { return }
        lastConnectionResetAt = now
        dmLog("link.reset (\(reason))")
        verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
        notifyRetryTimer?.invalidate(); notifyRetryTimer = nil
        subscriptionConfirmed = false
        forceResubscribe = false
        central?.cancelPeripheralConnection(p)
    }

    /// CoreBluetooth can restore a "connected" peripheral whose notification
    /// flag is cached true from an earlier (possibly failed/unpaired) CCCD
    /// write. If the Digit does not answer our HELLO/attestation, the daemon
    /// never got the encrypted CCCD write (g_ble_notify=0 ignores RX). Give
    /// the live shared link a moment to answer, then reset the connection.
    private func scheduleVerifySubscription(gen: Int) {
        verifySubscriptionTimer?.invalidate()
        verifySubscriptionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            guard let self, gen == self.attemptGen, !self.subscriptionConfirmed,
                  let p = self.peripheral, p.state == .connected, self.txChar != nil else { return }
            self.verifySubscriptionTimer = nil
            if Date().timeIntervalSince(self.lastRxAt) < 2.5 { return }
            self.resetConnectionForPairing(reason: "phantom subscription")
        }
    }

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

    @discardableResult
    private func attachToConnected() -> Bool {
        guard !userStopped, !callActive else { return false }
        guard let central, central.state == .poweredOn else { return false }
        if let p = peripheral, p.state == .connected {
            if rxChar == nil || txChar == nil { p.discoverServices([DigitBleLink.serviceUUID]) }
            return true
        }
        let connected = central.retrieveConnectedPeripherals(withServices: [DigitBleLink.serviceUUID])
        guard let p = connected.first(where: { $0.name == DigitBleLink.deviceName }) ?? connected.first else {
            return false
        }
        if let current = peripheral, current === p {
            if p.state == .connected && (rxChar == nil || txChar == nil) {
                p.discoverServices([DigitBleLink.serviceUUID])
            }
            return true
        }
        dmLog("attach.connected id=\(p.identifier.uuidString) name=\(p.name ?? "-") state=\(p.state.rawValue)")
        UserDefaults.standard.set(p.identifier.uuidString, forKey: DigitBleLink.knownKey)
        if p.state == .connected {
            connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
            stopFastAttach()
            nextGen()
            peripheral = p
            p.delegate = self
            rxChar = nil
            txChar = nil
            p.discoverServices([DigitBleLink.serviceUUID])
        } else {
            connect(p)
        }
        return true
    }

    private func beginScan() {
        guard !userStopped, !pausedForCall, !callActive else { return }
        guard let central, central.state == .poweredOn else { return }
        if let p = peripheral {
            if p.state == .connected || p.state == .connecting { return }
            // Clear a stale disconnected handle instead of blocking forever.
            peripheral = nil
            rxChar = nil
            txChar = nil
        }
        guard !central.isScanning else { return }
        let background = UIApplication.shared.applicationState != .active
        dmLog("scan.begin background=\(background)")
        if background {
            // iOS only delivers results to background scans filtered on a
            // service UUID. The Digit advertises FEF0 alongside its name.
            central.scanForPeripherals(withServices: [DigitBleLink.wakeServiceUUID], options: nil)
        } else {
            // Foreground: unfiltered catches the name even from older builds.
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
    }

    private func connect(_ p: CBPeripheral) {
        dmLog("connect.begin id=\(p.identifier.uuidString)")
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        stopFastAttach()
        let gen = nextGen()
        peripheral = p
        p.delegate = self
        rxChar = nil
        txChar = nil
        if p.state != .connected {
            central?.connect(p, options: nil)
        }
        // Do not cancel a pending connection on a short 4 s timeout: iOS 27's
        // LeConnectionDenyList blocks a peripheral after repeated outgoing
        // cancels. Let CoreBluetooth keep the attempt pending until
        // didConnect / didFailToConnect; recover only after a conservative
        // exponential backoff if it stays .connecting.
        armConnectWatchdog(gen: gen)
        startFastAttach(gen: gen)
    }

    private func armConnectWatchdog(gen: Int) {
        connectWatchdogTimer?.invalidate()
        let delay = min(10.0 * pow(2.0, Double(min(connectStuckCount, 3))), 60.0)
        connectWatchdogTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, gen == self.attemptGen, !self.isUp, !self.userStopped,
                  let p = self.peripheral, p.state == .connecting else { return }
            self.connectStuckCount += 1
            dmLog("connect.stuck -> cancel/retry (\(self.connectStuckCount))")
            self.connectWatchdogTimer = nil
            self.stopFastAttach()
            self.central?.cancelPeripheralConnection(p)
        }
    }

    // MARK: sending

    @discardableResult
    func sendLine(_ line: String) -> Bool {
        guard isUp, var data = (line + "\n").data(using: .utf8) else { return false }
        if writing && Date().timeIntervalSince(lastWriteAt) > 2.0 { writing = false }
        while !data.isEmpty {
            let n = min(DigitBleLink.chunk, data.count)
            var frame = Data(DigitBleLink.chunkTag)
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

    // MARK: attestation

    /// Ask the Digit to prove itself: a random nonce, signed with its Ed25519 key.
    func beginAttestation() {
        var nonce = [UInt8]()
        nonce.reserveCapacity(32)
        for _ in 0..<32 { nonce.append(UInt8.random(in: 0...255)) }
        let data = Data(nonce)
        attestNonces.append(data)
        if attestNonces.count > 5 { attestNonces.removeFirst() }
        lastChalAt = Date()
        isAttested = false
        _ = sendLine("CHAL \(data.base64EncodedString())")
        startAttestRetryTimer()
    }

    private func startAttestRetryTimer() {
        guard attestRetryTimer == nil else { return }
        attestRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self, !self.userStopped else { timer.invalidate(); return }
            if self.isAttested || !self.isUp {
                timer.invalidate()
                self.attestRetryTimer = nil
                return
            }
            if Date().timeIntervalSince(self.lastChalAt) < 10 { return }
            dmLog("attest.retry")
            self.beginAttestation()
        }
    }

    /// ATT <device_id> <pub_b64> <sig_b64> [cert]
    private func handleAttestation(_ fields: [String]) {
        guard fields.count >= 4,
              !attestNonces.isEmpty,
              let pubData = Data(base64Encoded: fields[2]),
              let sigData = Data(base64Encoded: fields[3]) else {
            dmLog("attest malformed (ignored)")
            return
        }
        var verified = false
        if let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) {
            for nonce in attestNonces {
                let message = Data("PhoneRelay-attest-v1:".utf8) + nonce
                if key.isValidSignature(sigData, for: message) {
                    verified = true
                    break
                }
            }
        }
        let trusted = verified && trustedDeviceKeys.contains(fields[2])
        dmLog("attest device=\(fields[1]) verified=\(verified) trusted=\(trusted)")
        if !trusted { return }
        _ = sendLine("AUTHOK")
        isAttested = true
        attestNonces.removeAll()
        attestRetryTimer?.invalidate()
        attestRetryTimer = nil
        delegate?.digitLink(self, attested: true)
    }

    // MARK: inbound

    private func feed(_ data: Data) {
        rxBuffer.append(data)
        while let idx = rxBuffer.firstIndex(of: 0x0A) {
            let lineData = rxBuffer.prefix(upTo: idx)
            rxBuffer = rxBuffer.suffix(from: rxBuffer.index(after: idx))
            guard var text = String(data: lineData, encoding: .utf8) else { continue }
            if text.hasSuffix("\r") { text.removeLast() }
            text = text.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            if text.hasPrefix("ATT ") {
                handleAttestation(text.split(separator: " ").map(String.init))
            } else {
                delegate?.digitLink(self, line: text)
            }
        }
        if rxBuffer.count > 8192 { rxBuffer.removeAll() }
    }
}

// MARK: - CBCentralManagerDelegate

extension DigitBleLink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        dmLog("central.state=\(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            if pausedForCall {
                if callActive {
                    // Bluetooth toggled while released for a call: re-arm the
                    // filtered wake scan so we can still be woken after it.
                    central.scanForPeripherals(withServices: [DigitBleLink.wakeServiceUUID], options: nil)
                    dmLog("pause.scan rearmed")
                    return
                }
                pausedForCall = false
            }
            guard !userStopped, !callActive else { return }
            reconnect()
        case .poweredOff, .unauthorized, .unsupported:
            delegate?.digitLink(self, ready: false)
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        dmLog("restore.count=\(restored.count) callActive=\(callActive)")
        if callActive {
            // Background relaunch during an active call: release any restored
            // connection instead of competing with PhoneRelay's call link.
            for p in restored where p.state == .connected || p.state == .connecting {
                central.cancelPeripheralConnection(p)
            }
            pausedForCall = true
            userStopped = false
            if central.state == .poweredOn {
                central.scanForPeripherals(withServices: [DigitBleLink.wakeServiceUUID], options: nil)
                dmLog("restore.callActive -> pause.scan started (wake UUID)")
            }
            return
        }
        guard let first = restored.first else {
            reconnect()
            return
        }
        if first.state == .connected {
            let gen = nextGen()
            peripheral = first
            first.delegate = self
            rxChar = nil
            txChar = nil
            subscriptionConfirmed = false
            first.discoverServices([DigitBleLink.serviceUUID])
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, gen == self.attemptGen, !self.isUp,
                      !self.userStopped,
                      UIApplication.shared.applicationState == .active else { return }
                dmLog("restore.timeout -> rescan")
                if let p = self.peripheral { self.central?.cancelPeripheralConnection(p) }
                self.peripheral = nil
                self.rxChar = nil
                self.txChar = nil
                self.nextGen()
                self.reconnect()
            }
        } else {
            connect(first)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // While released for an active call, ignore discoveries and keep the
        // filtered wake scan armed for after the call.
        if callActive {
            dmLog("discover.ignored (call active) id=\(peripheral.identifier.uuidString)")
            central.stopScan()
            if central.state == .poweredOn {
                central.scanForPeripherals(withServices: [DigitBleLink.wakeServiceUUID], options: nil)
            }
            return
        }
        let advertised = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let known = UserDefaults.standard.string(forKey: DigitBleLink.knownKey)
        let advertisedUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let matchesName = advertised == DigitBleLink.deviceName
        let matchesId = known != nil && peripheral.identifier.uuidString == known
        let matchesWake = advertisedUUIDs.contains(DigitBleLink.wakeServiceUUID)
        guard matchesName || matchesId || matchesWake else { return }
        dmLog("discover id=\(peripheral.identifier.uuidString) name=\(advertised ?? "-") wake=\(matchesWake) paused=\(pausedForCall) rssi=\(RSSI)")
        if pausedForCall {
            // Woken by the Digit's post-call wake advertisement: resume the
            // normal session state before attaching/reconnecting.
            dmLog("wake.resume id=\(peripheral.identifier.uuidString)")
            pausedForCall = false
            userStopped = false
            lastWakeResumeAt = Date()
        }
        central.stopScan()
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: DigitBleLink.knownKey)
        if !attachToConnected() { connect(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else {
            dmLog("connect.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        dmLog("connected id=\(peripheral.identifier.uuidString)")
        connectTimeouts = 0
        connectFailures = 0
        connectStuckCount = 0
        nextGen()
        connectWatchdogTimer?.invalidate(); connectWatchdogTimer = nil
        verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
        subscriptionConfirmed = false
        resubscribeRetries = 0
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        stopFastAttach()
        lastRxAt = Date()
        writing = false
        notifyRetries = 0
        txQueue.removeAll()
        peripheral.discoverServices([DigitBleLink.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else {
            dmLog("disconnect.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        dmLog("disconnected error=\(error?.localizedDescription ?? "none")")
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectWatchdogTimer?.invalidate(); connectWatchdogTimer = nil
        stopFastAttach()
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        attestRetryTimer?.invalidate()
        attestRetryTimer = nil
        attestNonces.removeAll()
        isAttested = false
        verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
        subscriptionConfirmed = false
        resubscribeRetries = 0
        forceResubscribe = false
        rxChar = nil
        txChar = nil
        writing = false
        txQueue.removeAll()
        rxBuffer.removeAll()
        self.peripheral = nil
        delegate?.digitLink(self, ready: false)
        let gen = nextGen()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, gen == self.attemptGen, !self.userStopped, !self.isUp else { return }
            self.reconnect()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self, gen == self.attemptGen, !self.userStopped, !self.isUp,
                  let central = self.central, central.state == .poweredOn,
                  UIApplication.shared.applicationState == .active else { return }
            if let p = self.peripheral {
                if p.state == .connected || p.state == .connecting { return }
                central.cancelPeripheralConnection(p)
            }
            dmLog("reconnect.timeout -> rescan")
            self.nextGen()
            self.peripheral = nil
            self.rxChar = nil
            self.txChar = nil
            UserDefaults.standard.removeObject(forKey: DigitBleLink.knownKey)
            central.stopScan()
            self.reconnect()
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral || self.peripheral == nil else {
            dmLog("connect.failed.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        dmLog("connect.failed error=\(error?.localizedDescription ?? "none")")
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectWatchdogTimer?.invalidate(); connectWatchdogTimer = nil
        stopFastAttach()
        verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
        subscriptionConfirmed = false
        forceResubscribe = false
        self.peripheral = nil
        rxChar = nil
        txChar = nil
        guard !userStopped, !pausedForCall else { return }
        connectFailures += 1
        let delay = min(pow(2.0, Double(max(0, connectFailures - 1))), 15.0)
        dmLog("connect.retry in \(Int(delay))s (failure \(connectFailures))")
        let gen = nextGen()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.attemptGen, !self.userStopped, !self.isUp else { return }
            self.reconnect()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension DigitBleLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else { return }
        for service in peripheral.services ?? [] where service.uuid == DigitBleLink.serviceUUID {
            peripheral.discoverCharacteristics([DigitBleLink.rxUUID, DigitBleLink.txUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { return }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == DigitBleLink.rxUUID { rxChar = characteristic }
            if characteristic.uuid == DigitBleLink.txUUID {
                txChar = characteristic
            }
        }
        guard let tx = txChar else { return }
        lastRxAt = Date()
        if tx.isNotifying {
            // Already subscribed: reuse it instead of forcing CCCD 0 -> 1
            // (disabling fails with "Unknown error." while PhoneRelay holds
            // the shared subscription). Re-attest over the live subscription.
            // If the daemon does not answer soon, the flag was only cached
            // from a failed write -> force a real CCCD subscribe.
            forceResubscribe = false
            notifyRetries = 0
            notifyRetryTimer?.invalidate()
            notifyRetryTimer = nil
            delegate?.digitLink(self, ready: rxChar != nil)
            if !subscriptionConfirmed { scheduleVerifySubscription(gen: attemptGen) }
        } else {
            // Ready only after the encrypted CCCD write (i.e. after pairing).
            forceResubscribe = false
            resubscribeRetries = 0
            peripheral.setNotifyValue(true, for: tx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // The protected CCCD makes iOS show its pairing prompt. The first
            // write fails, and the user may take a while to confirm, so keep
            // retrying for as long as the link stays connected.
            if characteristic.uuid == DigitBleLink.txUUID {
                if forceResubscribe {
                    resubscribeRetries += 1
                    if resubscribeRetries <= 5 || resubscribeRetries % 15 == 0 {
                        dmLog("cccd.resubscribe.error=\(error.localizedDescription) retry=\(resubscribeRetries)")
                    }
                    let delay = min(pow(2.0, Double(max(0, resubscribeRetries - 1))), 10.0)
                    notifyRetryTimer?.invalidate()
                    let gen = attemptGen
                    notifyRetryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                        guard let self, gen == self.attemptGen, self.forceResubscribe else { return }
                        self.forceResubscribeNow()
                    }
                    return
                }
                notifyRetries += 1
                if notifyRetries <= 5 || notifyRetries % 15 == 0 {
                    dmLog("notify.error=\(error.localizedDescription) retry=\(notifyRetries)")
                }
                // The pairing prompt lasts ~30 s. If the user did not confirm
                // (or it was attempted while backgrounded), a fresh connection
                // is needed to trigger the prompt again.
                if notifyRetries >= 16, UIApplication.shared.applicationState == .active {
                    resetConnectionForPairing(reason: "pairing retry")
                    return
                }
                scheduleNotifyRetry()
            }
            return
        }
        guard characteristic.uuid == DigitBleLink.txUUID else { return }
        if !characteristic.isNotifying && forceResubscribe {
            forceResubscribe = false
            subscriptionConfirmed = false
            delegate?.digitLink(self, ready: false)
            if let tx = txChar { self.peripheral?.setNotifyValue(true, for: tx) }
            return
        }
        if characteristic.isNotifying {
            forceResubscribe = false
            subscriptionConfirmed = true
            resubscribeRetries = 0
            notifyRetries = 0
            lastRxAt = Date()
            verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
            notifyRetryTimer?.invalidate()
            notifyRetryTimer = nil
            delegate?.digitLink(self, ready: rxChar != nil)
        }
    }

    private func scheduleNotifyRetry() {
        notifyRetryTimer?.invalidate()
        let gen = attemptGen
        notifyRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            guard let self, gen == self.attemptGen, let tx = self.txChar,
                  self.peripheral?.state == .connected, !self.forceResubscribe,
                  !tx.isNotifying else { return }
            self.peripheral?.setNotifyValue(true, for: tx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writing = false
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == DigitBleLink.txUUID,
              let data = characteristic.value, !data.isEmpty else { return }
        lastRxAt = Date()
        if !forceResubscribe {
            subscriptionConfirmed = true
            resubscribeRetries = 0
            verifySubscriptionTimer?.invalidate(); verifySubscriptionTimer = nil
        }
        feed(data)
    }
}
