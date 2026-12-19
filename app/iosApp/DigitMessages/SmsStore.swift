import Foundation
import CallKit

/// Owns the Digit link and the local SMS archive for the companion app.
///
/// Messages are stored on this iPhone and never depend on the Digit being
/// reachable. Deleting a message here removes it from this device only; the
/// Digit keeps its own copy. The Digit is only asked for new messages on an
/// explicit sync (first run / Settings) or when it pushes `recv` events.
final class SmsStore: ObservableObject {
    let link = DigitBleLink()

    @Published private(set) var sims: [SmsSim] = []
    @Published private(set) var messages: [SmsMessage] = []
    @Published private(set) var syncing = false
    @Published var sending = false
    @Published var notice: String?
    @Published var linkUp = false
    @Published var attested = false
    @Published var lastSyncAt: Date?

    /// Which SIM sends new messages. Persisted across launches.
    @Published var sendSim: Int = UserDefaults.standard.integer(forKey: "dm.sendSim") {
        didSet { UserDefaults.standard.set(sendSim, forKey: "dm.sendSim") }
    }

    private var queue: [String] = []
    private var inFlight = false
    private var timer: Timer?

    // Call-aware lifecycle. The companion's background GATT session is needed
    // to receive SMS events, but iOS applies strict voice-priority LE timing
    // while HFP/SCO is active, which the Digit's controller cannot hold. Drop
    // the companion's BLE session for the duration of every call and resume
    // it afterwards; catch up on anything that arrived while disconnected.
    private let callObserver = CallStateObserver()
    private var wantsLink = false
    private var linkPausedForCall = false
    private var callEndedAt = Date.distantPast
    private var syncNotifyNew = false

    // Sync state
    private var syncOffset = 0
    private var syncReceived = 0
    private var pagesLeft = 0
    private static let pageSize = 50

    // Tombstones: ids deleted on this phone, so a later sync does not bring
    // them back. Nothing is sent to the Digit for a local delete.
    private var deletedIDs = Set<Int>()

    // MARK: persistence

    private let storeDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("DigitMessages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private var messagesURL: URL { storeDir.appendingPathComponent("messages.json") }
    private var simsURL: URL { storeDir.appendingPathComponent("sims.json") }
    private var deletedURL: URL { storeDir.appendingPathComponent("deleted.json") }

    init() {
        load()
        link.delegate = self
        link.isCallActive = { [weak self] in self?.callObserver.hasActiveCall ?? false }
        callObserver.onChange = { [weak self] active in
            self?.callStateChanged(active)
        }
    }

    private func load() {
        let dec = JSONDecoder()
        if let data = try? Data(contentsOf: messagesURL),
           let list = try? dec.decode([SmsMessage].self, from: data) {
            messages = list.sorted { ($0.ts ?? 0) > ($1.ts ?? 0) }
        }
        if let data = try? Data(contentsOf: simsURL),
           let list = try? dec.decode([SmsSim].self, from: data) {
            sims = list
        }
        if let data = try? Data(contentsOf: deletedURL),
           let list = try? dec.decode([Int].self, from: data) {
            deletedIDs = Set(list)
        }
    }

    private func save() {
        let enc = JSONEncoder()
        if let data = try? enc.encode(messages) { try? data.write(to: messagesURL, options: .atomic) }
        if let data = try? enc.encode(sims) { try? data.write(to: simsURL, options: .atomic) }
        if let data = try? enc.encode(Array(deletedIDs)) { try? data.write(to: deletedURL, options: .atomic) }
    }

    // MARK: lifecycle

    /// Called when the view appears or the app becomes active. Connection is
    /// event-driven normally (BLE notifications wake the app for SMS), but
    /// suppressed for the entire duration of any phone call.
    func start() {
        wantsLink = true
        applyLinkState()
    }

    func stop() {
        wantsLink = false
        link.stop()
        linkUp = false
        attested = false
        syncing = false
    }

    func appBecameActive() {
        wantsLink = true
        applyLinkState()
        if linkUp && attested {
            // Ask for queued SMS events only; no full LIST/SIMS sync on foreground.
            requestPendingEvents()
        }
    }

    private func applyLinkState() {
        if callObserver.hasActiveCall {
            pauseForCall(reason: "apply")
        } else {
            linkPausedForCall = false
            if wantsLink { link.start() }
        }
    }

    private func pauseForCall(reason: String = "ble") {
        let hadLink = linkUp || attested || link.isActive
        dmLog("call.pause reason=\(reason) hadLink=\(hadLink) already=\(linkPausedForCall)")
        linkPausedForCall = true
        timer?.invalidate()
        timer = nil
        inFlight = false
        syncing = false
        queue.removeAll()
        link.pauseForCall()
        linkUp = false
        attested = false
    }

    private func callStateChanged(_ active: Bool) {
        dmLog("call.state active=\(active) wantsLink=\(wantsLink) paused=\(linkPausedForCall)")
        if active {
            callEndedAt = .distantPast
            pauseForCall(reason: "callkit")
        } else {
            callEndedAt = Date()
            linkPausedForCall = false
            if wantsLink { link.start() }
        }
    }

    // MARK: threads

    /// Conversations, newest activity first.
    var threads: [SmsThread] {
        var grouped: [Int: [SmsMessage]] = [:]
        for message in messages {
            grouped[message.threadKey, default: []].append(message)
        }
        return grouped
            .compactMap { key, list in
                SmsThread(id: key, messages: list.sorted { ($0.ts ?? 0) > ($1.ts ?? 0) })
            }
            .sorted { $0.lastDate > $1.lastDate }
    }

    func messages(in thread: Int) -> [SmsMessage] {
        messages
            .filter { $0.threadKey == thread }
            .sorted { ($0.ts ?? 0) < ($1.ts ?? 0) }
    }

    // MARK: local delete

    /// Remove messages from THIS phone only. The Digit keeps its copy.
    func deleteLocal(ids: [Int]) {
        let set = Set(ids)
        messages.removeAll { set.contains($0.id) }
        deletedIDs.formUnion(set)
        save()
    }

    func deleteLocal(thread: Int) {
        deleteLocal(ids: messages.filter { $0.threadKey == thread }.map(\.id))
    }

    func deleteAllLocal() {
        deleteLocal(ids: messages.map(\.id))
    }

    /// Optimistically flip `read` locally (the Digit is also told with MARK).
    func markReadLocally(_ ids: [Int]) {
        let set = Set(ids)
        var changed = false
        for i in messages.indices where set.contains(messages[i].id) && messages[i].read != true {
            messages[i].read = true
            changed = true
        }
        if changed { save() }
    }

    // MARK: commands

    /// Fetch the SIM list and page through every message the Digit holds.
    func syncFromDigit(notifyNew: Bool = false) {
        guard !syncing else { return }
        guard link.isUp, link.isAttested else {
            notice = "Connect to the Digit first"
            return
        }
        syncing = true
        syncNotifyNew = notifyNew
        notice = nil
        syncOffset = 0
        syncReceived = 0
        enqueue("SIMS")
        requestNextPage()
    }

    private func requestNextPage() {
        enqueue("LIST \(syncOffset) \(SmsStore.pageSize)")
    }

    func send(to: String, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !to.isEmpty else { return }
        let b64to = Data(to.utf8).base64EncodedString()
        let b64body = Data(trimmed.utf8).base64EncodedString()
        sending = true
        enqueue("SEND \(sendSim) \(b64to) \(b64body)")
    }

    func markRead(_ ids: [Int]) {
        markReadLocally(ids)
        for id in ids.prefix(20) { enqueue("MARK \(id)") }
    }

    private func enqueue(_ command: String) {
        queue.append(command)
        pump()
    }

    private func pump() {
        guard !inFlight, !queue.isEmpty else { return }
        guard link.isUp, link.isAttested else {
            queue.removeAll()
            syncing = false
            notice = "Digit link is down"
            return
        }
        let command = queue.removeFirst()
        inFlight = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 16, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.inFlight = false
            self.syncing = false
            dmLog("sms: no reply to \(command)")
            self.notice = "Digit did not answer"
            self.pump()
        }
        if !link.sendLine("SMS \(command)") {
            inFlight = false
            syncing = false
            timer?.invalidate()
            notice = "Could not reach the Digit"
        }
    }

    // MARK: replies

    private func handle(line: String) {
        let payload = String(line.dropFirst(4))   // after "SMS "
        if payload == "BUSY" {
            timer?.invalidate()
            inFlight = false
            return
        }
        guard let data = payload.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(SmsEnvelope.self, from: data) else {
            dmLog("sms: could not decode \(payload.prefix(60))")
            return
        }

        // Unsolicited push events / event-queue replies must not disturb an
        // in-flight command (SEND/LIST/SIMS); only command replies clear it.
        if envelope.t == "recv" || envelope.t == "sentmsg" || envelope.t == "pending" {
            handleEvent(envelope)
            return
        }

        timer?.invalidate()
        inFlight = false

        switch envelope.t {
        case "sims":
            sims = envelope.sims ?? []
            save()
            if sendSim >= sims.count { sendSim = 0 }
        case "list":
            let page = envelope.msgs ?? []
            if let err = envelope.err {
                notice = "Digit: \(err)"
                syncing = false
            } else {
                let shouldNotify = syncNotifyNew && lastSyncAt != nil
                mergeFromDigit(page, notifyNewIncoming: shouldNotify)
                syncReceived += page.count
                syncOffset += page.count
                if syncing && !page.isEmpty &&
                    (page.count >= SmsStore.pageSize || envelope.more == true) {
                    requestNextPage()
                } else {
                    finishSync()
                }
            }
        case "sent":
            sending = false
            if envelope.ok == false {
                notice = "Send failed: \(envelope.err ?? "unknown error")"
            } else {
                notice = nil
                // Pull the stored record so the sent bubble appears locally.
                if let id = envelope.id { enqueue("READ \(id)") }
            }
        case "msg":
            if let message = envelope.msg { mergeFromDigit([message]) }
        case "err":
            sending = false
            syncing = false
            notice = "Digit error: \(envelope.err ?? "timeout")"
        default:
            break   // ok / smsc / api
        }
        pump()
    }

    private func requestPendingEvents() {
        guard link.isUp, link.isAttested else { return }
        _ = link.sendLine("SMS PENDING")
        dmLog("sms.pending requested")
    }

    /// Handle push events and queued-event replies from the Digit daemon.
    private func handleEvent(_ envelope: SmsEnvelope) {
        switch envelope.t {
        case "recv":
            guard let message = envelope.msg else { return }
            let added = mergeFromDigit([message])
            if !added.isEmpty && message.incoming {
                notice = "New message from \(message.address)"
                SmsNotifier.shared.post(message)
            }
            _ = link.sendLine("SMS ACK \(message.id)")
            dmLog("sms.recv id=\(message.id) new=\(!added.isEmpty) -> ACK")
        case "sentmsg":
            guard let message = envelope.msg else { return }
            mergeFromDigit([message])
            _ = link.sendLine("SMS ACK \(message.id)")
            dmLog("sms.sentmsg id=\(message.id) -> ACK")
        case "pending":
            let need = envelope.needSync ?? false
            dmLog("sms.pending n=\(envelope.n ?? -1) needSync=\(need) syncing=\(syncing)")
            if need && !syncing {
                // Only after an actual queue overflow: one full sync clears it.
                syncFromDigit(notifyNew: true)
            }
        default:
            break
        }
    }

    @discardableResult
    private func mergeFromDigit(_ incoming: [SmsMessage], notifyNewIncoming: Bool = false) -> [SmsMessage] {
        guard !incoming.isEmpty else { return [] }
        var byID: [Int: SmsMessage] = [:]
        for m in messages { byID[m.id] = m }
        var newlyReceived: [SmsMessage] = []
        var newlyAdded: [SmsMessage] = []
        for var m in incoming {
            if deletedIDs.contains(m.id) { continue }
            if let existing = byID[m.id] {
                // Keep our local read state if we already marked it read.
                if existing.read == true { m.read = true }
            } else {
                newlyAdded.append(m)
                if m.incoming && !(m.read ?? false) { newlyReceived.append(m) }
            }
            byID[m.id] = m
        }
        messages = byID.values.sorted { ($0.ts ?? 0) > ($1.ts ?? 0) }
        save()
        if notifyNewIncoming {
            for m in newlyReceived { SmsNotifier.shared.post(m) }
        }
        return newlyAdded
    }

    private func finishSync() {
        syncing = false
        lastSyncAt = Date()
        pagesLeft = 0
        syncNotifyNew = false
        // Let the daemon clear its overflow fallback flag.
        _ = link.sendLine("SMS SYNCED")
        notice = syncReceived > 0 ? "Synced \(syncReceived) message\(syncReceived == 1 ? "" : "s")" : "Already up to date"
    }
}

// MARK: - Link delegate

extension SmsStore: DigitBleLinkDelegate {
    func digitLink(_ link: DigitBleLink, ready: Bool) {
        if ready && !linkUp {
            link.beginAttestation()
        }
        linkUp = ready
        if !ready {
            attested = false
            syncing = false
        }
    }

    func digitLink(_ link: DigitBleLink, attested: Bool) {
        self.attested = attested
        if !attested {
            syncing = false
            return
        }
        // Event-based catch-up: ask the daemon for unacked queued SMS events
        // (incoming SMS and native-app sends). No full LIST/SIMS sync here.
        dmLog("attested -> SMS PENDING syncing=\(syncing)")
        requestPendingEvents()
    }

    func digitLink(_ link: DigitBleLink, line: String) {
        if line == "RING" || line.hasPrefix("STATE ") {
            // Call-state frames are broadcast over the shared TX characteristic.
            // Release the companion's GATT session before audio/SCO starts so
            // iOS does not apply voice-prioritized LE timing to the Digit link.
            let callEnded = (line == "STATE ENDED")
            dmLog("ble.callLine '\(line)' callkit=\(callObserver.hasActiveCall)")
            if callEnded {
                callEndedAt = Date()
                if !callObserver.hasActiveCall {
                    linkPausedForCall = false
                    if wantsLink { link.start() }
                }
            } else if line == "RING" || callObserver.hasActiveCall
                        || Date().timeIntervalSince(callEndedAt) > 5 {
                pauseForCall(reason: "ble")
            } else {
                // A re-asserted STATE ACTIVE can arrive just after the call
                // ended; do not release the link we just resumed for it.
                dmLog("ble.callLine ignored stale '\(line)' after call end")
            }
            return
        }
        guard line.hasPrefix("SMS ") else { return }
        handle(line: line)
    }
}

/// Observes every CallKit call on the iPhone (including PhoneRelay's calls) so
/// the SMS companion can pause its background BLE session for the call's whole
/// duration and resume immediately after.
final class CallStateObserver: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var onChange: ((Bool) -> Void)?

    override init() {
        super.init()
        observer.setDelegate(self, queue: .main)
    }

    var hasActiveCall: Bool {
        observer.calls.contains { !$0.hasEnded }
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let active = hasActiveCall
        dmLog("callObserver active=\(active)")
        onChange?(active)
    }
}
