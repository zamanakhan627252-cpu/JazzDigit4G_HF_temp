import Foundation
import CoreBluetooth
import CryptoKit
import UIKit

func dmLog(_ message: String) {
    NSLog("DM %@", message)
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

    /// The Digit advertises its name only (no service UUID), so discovery is by
    /// name and reconnects use the saved CoreBluetooth identifier.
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

    private(set) var isAttested = false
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
    private var notifyRetries = 0
    private var notifyRetryTimer: Timer?
    private var connectTimeoutTimer: Timer?
    private var fastAttachTimer: Timer?
    private var forceResubscribe = false
    private var lastRxAt = Date.distantPast
    private var attestNonces: [Data] = []
    private var lastChalAt = Date.distantPast
    private var attestRetryTimer: Timer?
    /// Generation of the current connection attempt; stale timers from earlier
    /// attempts become no-ops instead of cancelling fresh connections.
    private var attemptGen = 0
    private var connectTimeouts = 0
    private var connectFailures = 0
    private var connectStartedAt: Date?
    private var writeWatchdogTimer: Timer?
    private static let connectTimeout: TimeInterval = 20.0
    private static let setupTimeout: TimeInterval = 30.0

    private enum WatchdogPhase {
        case connecting
        case setup
    }

    @discardableResult
    private func nextGen() -> Int {
        attemptGen += 1
        return attemptGen
    }

    private func armConnectWatchdog(gen: Int, after seconds: TimeInterval, phase: WatchdogPhase) {
        connectTimeoutTimer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            self?.connectWatchdogFired(gen: gen, phase: phase)
        }
        RunLoop.main.add(timer, forMode: .common)
        connectTimeoutTimer = timer
    }

    private func cancelConnectWatchdog() {
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectStartedAt = nil
    }

    private func connectWatchdogFired(gen: Int, phase: WatchdogPhase) {
        guard gen == attemptGen else { return }
        connectTimeoutTimer = nil
        guard !userStopped, !isUp, let p = peripheral else { return }
        switch phase {
        case .connecting:
            guard p.state == .connecting else { return }
            if attachToConnected() { return }
            dmLog("connect.timeout -> retry")
        case .setup:
            guard p.state == .connected else { return }
            dmLog("setup.timeout -> retry")
        }
        nextGen()
        connectStartedAt = nil
        stopFastAttach()
        peripheral = nil
        rxChar = nil
        txChar = nil
        writing = false
        txQueue.removeAll()
        rxBuffer.removeAll()
        central?.cancelPeripheralConnection(p)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, !self.userStopped, !self.isUp else { return }
            self.reconnect()
        }
    }

    // MARK: lifecycle

    func start() {
        userStopped = false
        dmLog("ble.start existing=\(central == nil ? "no" : "yes")")
        if central == nil {
            central = CBCentralManager(
                delegate: self,
                queue: .main,
                options: [CBCentralManagerOptionRestoreIdentifierKey: DigitBleLink.restoreKey]
            )
        } else if let central, central.state == .poweredOn {
            if isUp {
                // Foreground return: re-attest immediately if the Digit's idle
                // watchdog dropped its logical state while the link stayed up.
                if Date().timeIntervalSince(lastRxAt) > 15 { recoverStaleLink() }
            } else {
                // Foreground return: an unfiltered scan started while backgrounded
                // can stay "isScanning" without delivering results. Stop it and
                // retry known/scan so the Digit link comes back immediately.
                nextGen()
                connectTimeoutTimer?.invalidate()
                connectTimeoutTimer = nil
                connectStartedAt = nil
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
                guard let self, !self.userStopped else { return }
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
        if central?.state == .poweredOn, central?.isScanning != true, !isUp { reconnect() }
    }

    func stop() {
        userStopped = true
        nextGen()
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectStartedAt = nil
        writeWatchdogTimer?.invalidate()
        writeWatchdogTimer = nil
        fastAttachTimer?.invalidate()
        fastAttachTimer = nil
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
        guard !userStopped else { return }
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
        guard !userStopped else { return false }
        guard let central, central.state == .poweredOn, peripheral == nil else { return false }
        guard let idStr = UserDefaults.standard.string(forKey: DigitBleLink.knownKey),
              let id = UUID(uuidString: idStr),
              let p = central.retrievePeripherals(withIdentifiers: [id]).first else { return false }
        dmLog("connect.known id=\(id.uuidString)")
        peripheral = p
        p.delegate = self
        if p.state == .connected {
            let gen = nextGen()
            connectStartedAt = Date()
            armConnectWatchdog(gen: gen, after: DigitBleLink.setupTimeout, phase: .setup)
            p.discoverServices([DigitBleLink.serviceUUID])
        } else if p.state == .connecting {
            let gen = nextGen()
            connectStartedAt = Date()
            armConnectWatchdog(gen: gen, after: DigitBleLink.connectTimeout, phase: .connecting)
            startFastAttach(gen: gen)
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
        _ = tx
        // Re-attest over the existing subscription (CCCD 0 -> 1 is rejected by
        // iOS while the other Digit app holds the shared link).
        forceResubscribe = false
        delegate?.digitLink(self, ready: false)
        delegate?.digitLink(self, ready: true)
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
        guard !userStopped else { return false }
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
            guard p.state == .connected else { return false }
            if rxChar == nil || txChar == nil {
                p.discoverServices([DigitBleLink.serviceUUID])
            }
            return true
        }
        dmLog("attach.connected id=\(p.identifier.uuidString) name=\(p.name ?? "-") state=\(p.state.rawValue)")
        UserDefaults.standard.set(p.identifier.uuidString, forKey: DigitBleLink.knownKey)
        if p.state == .connected {
            let gen = nextGen()
            connectTimeoutTimer?.invalidate()
            connectTimeoutTimer = nil
            stopFastAttach()
            peripheral = p
            p.delegate = self
            rxChar = nil
            txChar = nil
            connectStartedAt = Date()
            armConnectWatchdog(gen: gen, after: DigitBleLink.setupTimeout, phase: .setup)
            p.discoverServices([DigitBleLink.serviceUUID])
        } else {
            connect(p)
        }
        return true
    }

    private func beginScan() {
        guard !userStopped else { return }
        guard let central, central.state == .poweredOn else { return }
        if let p = peripheral {
            if p.state == .connected || p.state == .connecting { return }
            // Clear a stale disconnected handle instead of blocking forever.
            peripheral = nil
            rxChar = nil
            txChar = nil
        }
        guard !central.isScanning else { return }
        dmLog("scan.begin")
        // Unfiltered: the Digit's advertisement carries only the local name.
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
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
        connectStartedAt = Date()
        if p.state != .connected {
            central?.connect(p, options: nil)
            armConnectWatchdog(gen: gen, after: DigitBleLink.connectTimeout, phase: .connecting)
        } else {
            armConnectWatchdog(gen: gen, after: DigitBleLink.setupTimeout, phase: .setup)
        }
        // Single bounded watchdog instead of a 4s cancel loop.
        startFastAttach(gen: gen)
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
        writeWatchdogTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.writing && Date().timeIntervalSince(self.lastWriteAt) > 2.0 {
                self.writing = false
                dmLog("write.timeout -> continue")
                self.pump()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        writeWatchdogTimer = timer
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
            guard !userStopped else { return }
            reconnect()
        case .poweredOff, .unauthorized, .unsupported:
            delegate?.digitLink(self, ready: false)
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        dmLog("restore.count=\(restored.count)")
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
        let advertised = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let known = UserDefaults.standard.string(forKey: DigitBleLink.knownKey)
        let matchesName = advertised == DigitBleLink.deviceName
        let matchesId = known != nil && peripheral.identifier.uuidString == known
        guard matchesName || matchesId else { return }
        dmLog("discover id=\(peripheral.identifier.uuidString) name=\(advertised ?? "-") rssi=\(RSSI)")
        central.stopScan()
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: DigitBleLink.knownKey)
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral else {
            dmLog("connect.ignored stale id=\(peripheral.identifier.uuidString)")
            return
        }
        dmLog("connected id=\(peripheral.identifier.uuidString)")
        connectTimeouts = 0
        connectFailures = 0
        let gen = nextGen()
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = nil
        connectStartedAt = Date()
        stopFastAttach()
        lastRxAt = Date()
        writing = false
        writeWatchdogTimer?.invalidate()
        writeWatchdogTimer = nil
        notifyRetries = 0
        txQueue.removeAll()
        armConnectWatchdog(gen: gen, after: DigitBleLink.setupTimeout, phase: .setup)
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
        connectStartedAt = nil
        writeWatchdogTimer?.invalidate()
        writeWatchdogTimer = nil
        stopFastAttach()
        notifyRetryTimer?.invalidate()
        notifyRetryTimer = nil
        attestRetryTimer?.invalidate()
        attestRetryTimer = nil
        attestNonces.removeAll()
        isAttested = false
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
        connectStartedAt = nil
        stopFastAttach()
        self.peripheral = nil
        rxChar = nil
        txChar = nil
        guard !userStopped else { return }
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
            forceResubscribe = false
            notifyRetries = 0
            notifyRetryTimer?.invalidate()
            notifyRetryTimer = nil
            cancelConnectWatchdog()
            delegate?.digitLink(self, ready: rxChar != nil)
        } else {
            // Ready only after the encrypted CCCD write (i.e. after pairing).
            peripheral.setNotifyValue(true, for: tx)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            // The protected CCCD makes iOS show its pairing prompt. The first
            // write fails, and the user may take a while to confirm, so keep
            // retrying for as long as the link stays connected.
            if characteristic.uuid == DigitBleLink.txUUID {
                notifyRetries += 1
                if notifyRetries <= 5 || notifyRetries % 15 == 0 {
                    dmLog("notify.error=\(error.localizedDescription) retry=\(notifyRetries)")
                }
                scheduleNotifyRetry()
            }
            return
        }
        guard characteristic.uuid == DigitBleLink.txUUID else { return }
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
            cancelConnectWatchdog()
            delegate?.digitLink(self, ready: rxChar != nil)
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
        writeWatchdogTimer?.invalidate()
        writeWatchdogTimer = nil
        if let error {
            dmLog("write.error=\(error.localizedDescription)")
        }
        writing = false
        pump()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == DigitBleLink.txUUID,
              let data = characteristic.value, !data.isEmpty else { return }
        lastRxAt = Date()
        feed(data)
    }
}
