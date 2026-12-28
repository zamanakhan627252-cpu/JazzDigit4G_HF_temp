import Foundation

enum SmsLinkMode: String {
    case bluetooth
    case wifi
}

/// Owns the SIM-phone link and the local SMS archive for the companion app.
///
/// The same app supports both SIM phones: Digit over BLE and A04's PhoneRelay
/// dialer over Wi-Fi (LAN). Messages are stored on this iPhone and never depend
/// on the SIM phone being reachable. Deleting a message here removes it from
/// this device only; the SIM phone keeps its own copy. The SIM phone is only
/// asked for new messages on an explicit sync (first run / Settings) or when it
/// pushes `recv` events.
final class SmsStore: ObservableObject {
    let link = DigitBleLink()
    let lan = LanSmsClient()

    @Published private(set) var sims: [SmsSim] = []
    @Published private(set) var messages: [SmsMessage] = []
    @Published private(set) var syncing = false
    @Published var sending = false
    @Published var notice: String?
    @Published var linkUp = false
    @Published var attested = false
    @Published var lastSyncAt: Date?
    @Published private(set) var lanStatus = "disconnected"

    @Published var linkMode: SmsLinkMode =
        SmsLinkMode(rawValue: UserDefaults.standard.string(forKey: "dm.linkMode") ?? "") ?? .bluetooth {
        didSet {
            guard linkMode != oldValue else { return }
            UserDefaults.standard.set(linkMode.rawValue, forKey: "dm.linkMode")
            switchLink()
        }
    }

    @Published var lanHost: String = UserDefaults.standard.string(forKey: "dm.lanHost") ?? "" {
        didSet {
            UserDefaults.standard.set(lanHost, forKey: "dm.lanHost")
            lan.host = lanHost
        }
    }

    @Published var lanToken: String = DmKeychain.string("lanPairingToken") ?? "" {
        didSet {
            DmKeychain.set(lanToken, for: "lanPairingToken")
            lan.token = lanToken
        }
    }

    /// Which SIM sends new messages. Persisted across launches.
    @Published var sendSim: Int = UserDefaults.standard.integer(forKey: "dm.sendSim") {
        didSet { UserDefaults.standard.set(sendSim, forKey: "dm.sendSim") }
    }

    private var queue: [String] = []
    private var inFlight = false
    private var timer: Timer?
    private var pendingSend: (to: String, body: String, sid: Int)?

    // Sync state
    private var syncOffset = 0
    private var syncReceived = 0
    private var pagesLeft = 0
    private static let pageSize = 50
    /// Auto-sync after a reconnect is deliberately small and stops as soon as a
    /// page contains only messages already archived locally. A full-page BLE
    /// burst blocks the Digit daemon for seconds; pulling the entire history on
    /// every reconnect kept it busy for minutes and starved STATE/PING/PONG.
    private static let autoPageSize = 10
    private var syncAuto = false
    private var syncPageSize = SmsStore.pageSize
    /// While a reconnect sync is running, only newly arrived messages after the
    /// previous connection time are posted as notifications (not the whole
    /// historical inbox on first launch).
    private var syncNotifySince: Date?

    private var lastLinkUpAt: Date {
        get {
            let t = UserDefaults.standard.double(forKey: "dm.lastLinkUpAt")
            return t > 0 ? Date(timeIntervalSince1970: t) : .distantPast
        }
        set { UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: "dm.lastLinkUpAt") }
    }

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
        lan.host = lanHost
        lan.token = lanToken
        lan.onState = { [weak self] connected, isAttested, status in
            self?.lanStateChanged(connected, isAttested, status)
        }
        lan.onLine = { [weak self] line in
            guard let self, line.hasPrefix("SMS ") else { return }
            self.handle(line: line)
        }
        // Instantiate the CBCentralManager in the launch path (including a
        // background CoreBluetooth state-restoration launch), not only when
        // the view appears. Otherwise iOS can suspend the app without a live
        // central and no background reconnect or recv notification wakes it.
        if linkMode == .bluetooth { link.start() }
    }

    private var transportReady: Bool {
        linkMode == .bluetooth ? link.isUp : lan.isConnected
    }

    private var transportAttested: Bool {
        linkMode == .bluetooth ? link.isAttested : lan.isAttested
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

    func start() {
        switch linkMode {
        case .bluetooth:
            lan.stop()
            link.start()
        case .wifi:
            link.stop()
            lan.start()
        }
    }

    func stop() {
        link.stop()
        lan.stop()
    }

    private func switchLink() {
        timer?.invalidate()
        timer = nil
        inFlight = false
        queue.removeAll()
        syncing = false
        sending = false
        pendingSend = nil
        linkUp = false
        attested = false
        switch linkMode {
        case .bluetooth:
            lan.stop()
            link.start()
        case .wifi:
            link.stop()
            lan.start()
        }
    }

    func connectLan() {
        lanHost = lanHost.trimmingCharacters(in: .whitespacesAndNewlines)
        lanToken = lanToken.trimmingCharacters(in: .whitespacesAndNewlines)
        linkUp = false
        attested = false
        lan.connect(host: lanHost, token: lanToken)
    }

    func disconnectLan() {
        lan.disconnect()
        if linkMode == .wifi {
            linkUp = false
            attested = false
            syncing = false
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

    /// Fetch the SIM list and page through every message the SIM phone holds.
    func syncFromDigit() {
        startSync(notifySince: nil, auto: false)
    }

    private func startSync(notifySince: Date?, auto: Bool) {
        guard !syncing else { return }
        guard transportReady, transportAttested else {
            notice = "Connect to the SIM phone first"
            return
        }
        syncing = true
        notice = nil
        syncOffset = 0
        syncReceived = 0
        syncAuto = auto
        syncPageSize = auto ? SmsStore.autoPageSize : SmsStore.pageSize
        syncNotifySince = notifySince
        enqueue("SIMS")
        requestNextPage()
    }

    private func requestNextPage() {
        enqueue("LIST \(syncOffset) \(syncPageSize)")
    }

    private func scheduleNextAutoPage() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.syncing, self.syncAuto else { return }
            self.requestNextPage()
        }
    }

    func send(to: String, body: String) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !to.isEmpty else { return }
        let b64to = Data(to.utf8).base64EncodedString()
        let b64body = Data(trimmed.utf8).base64EncodedString()
        sending = true
        pendingSend = (to, trimmed, sendSim)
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
        guard transportReady, transportAttested else {
            queue.removeAll()
            syncing = false
            notice = "SIM phone link is down"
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
            self.notice = "SIM phone did not answer"
            self.pump()
        }
        let sent = linkMode == .bluetooth
            ? link.sendLine("SMS \(command)")
            : lan.sendLine("SMS \(command)")
        if !sent {
            inFlight = false
            syncing = false
            timer?.invalidate()
            notice = "Could not reach the SIM phone"
        }
    }

    // MARK: replies

    private func handle(line: String) {
        let payload = String(line.dropFirst(4))   // after "SMS "
        if payload == "BUSY" {
            timer?.invalidate()
            inFlight = false
            pump()
            return
        }
        guard let data = payload.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(SmsEnvelope.self, from: data) else {
            dmLog("sms: could not decode \(payload.prefix(60))")
            return
        }
        // `recv` is unsolicited and can arrive while a LIST/READ command is
        // still awaiting its reply; it must not clear the in-flight timer.
        if envelope.t == "recv" {
            if let message = envelope.msg {
                let added = mergeFromDigit([message])
                if added.contains(where: { $0.id == message.id }) {
                    notice = "New message from \(message.address)"
                    SmsNotifier.shared.post(message)
                }
            }
            return
        }
        timer?.invalidate()
        inFlight = false

        switch envelope.t {
        case "sims":
            sims = envelope.sims ?? []
            save()
            if !sims.contains(where: { $0.sid == sendSim }) { sendSim = sims.first?.sid ?? 0 }
        case "list":
            let page = envelope.msgs ?? []
            if let err = envelope.err {
                notice = "SIM phone: \(err)"
                syncing = false
            } else {
                let knownIDs = Set(messages.map(\.id))
                let added = mergeFromDigit(page, notifySince: syncNotifySince)
                let hasNew = added.contains { !knownIDs.contains($0.id) }
                syncReceived += page.count
                syncOffset += page.count
                let hasMore = !page.isEmpty &&
                    (page.count >= syncPageSize || envelope.more == true)
                if syncAuto {
                    // Stop at the first page with no new messages: the archive
                    // is caught up and older pages are already stored locally.
                    if syncing && hasMore && hasNew {
                        scheduleNextAutoPage()
                    } else {
                        finishSync()
                    }
                } else if syncing && hasMore {
                    requestNextPage()
                } else {
                    finishSync()
                }
            }
        case "sent":
            sending = false
            let pending = pendingSend
            pendingSend = nil
            if envelope.ok == false {
                notice = "Send failed: \(envelope.err ?? "unknown error")"
            } else {
                notice = nil
                // Pull the stored record so the sent bubble appears locally.
                if let id = envelope.id {
                    enqueue("READ \(id)")
                } else if let p = pending {
                    // A04's SmsManager send is not written to the stock SMS
                    // provider by a non-default app, so show the sent bubble
                    // optimistically in the local archive. Reuse the thread id
                    // already known for this address, else a stable negative id
                    // that is re-keyed when a real provider thread arrives.
                    let nowMS = Date().timeIntervalSince1970 * 1000
                    let tmpId = -Int(nowMS) - Int.random(in: 0..<1000)
                    let existingThread = messages.first {
                        $0.address == p.to && $0.thread != nil
                    }?.thread
                    let threadId: Int = existingThread ?? {
                        var h = 0
                        for u in p.to.unicodeScalars {
                            h = (h &* 31 &+ Int(u.value)) & 0x3fff_ffff
                        }
                        return -(h == 0 ? 1 : h)
                    }()
                    let icc = sims.first { $0.sid == p.sid }?.icc
                    let msg = SmsMessage(
                        id: tmpId,
                        thread: threadId,
                        from: "",
                        to: p.to,
                        body: p.body,
                        ts: nowMS,
                        type: 2,
                        read: true,
                        sid: p.sid,
                        icc: icc,
                        delivery: "sent"
                    )
                    mergeFromDigit([msg])
                }
            }
        case "msg":
            if let message = envelope.msg { mergeFromDigit([message]) }
        case "err":
            sending = false
            pendingSend = nil
            syncing = false
            notice = "SIM phone error: \(envelope.err ?? "timeout")"
        default:
            break   // ok / smsc / api
        }
        pump()
    }

    @discardableResult
    private func mergeFromDigit(_ incoming: [SmsMessage], notifySince: Date? = nil) -> [SmsMessage] {
        guard !incoming.isEmpty else { return [] }
        // A real provider thread id arriving for an address whose only messages
        // were optimistic sends (negative synthetic thread) adopts the bubble.
        var realThreadByAddress: [String: Int] = [:]
        for m in incoming {
            if let t = m.thread, t >= 0, !m.address.isEmpty, realThreadByAddress[m.address] == nil {
                realThreadByAddress[m.address] = t
            }
        }
        if !realThreadByAddress.isEmpty {
            for i in messages.indices where (messages[i].thread ?? 0) < 0 {
                if let real = realThreadByAddress[messages[i].address] {
                    messages[i].thread = real
                }
            }
        }
        var byID: [Int: SmsMessage] = [:]
        for m in messages { byID[m.id] = m }
        var newlyAdded: [SmsMessage] = []
        for var m in incoming {
            if deletedIDs.contains(m.id) { continue }
            if let existing = byID[m.id] {
                // Keep our local read state if we already marked it read.
                if existing.read == true { m.read = true }
            } else {
                newlyAdded.append(m)
            }
            byID[m.id] = m
        }
        messages = byID.values.sorted { ($0.ts ?? 0) > ($1.ts ?? 0) }
        save()
        if let since = notifySince {
            for m in newlyAdded where m.incoming && !(m.read ?? false) && m.date > since {
                if !m.address.isEmpty { SmsNotifier.shared.post(m) }
            }
        }
        return newlyAdded
    }

    private func finishSync() {
        syncing = false
        lastSyncAt = Date()
        pagesLeft = 0
        syncNotifySince = nil
        syncAuto = false
        syncPageSize = SmsStore.pageSize
        notice = syncReceived > 0 ? "Synced \(syncReceived) message\(syncReceived == 1 ? "" : "s")" : "Already up to date"
    }
}

// MARK: - Link delegate

extension SmsStore: DigitBleLinkDelegate {
    func digitLink(_ link: DigitBleLink, ready: Bool) {
        guard linkMode == .bluetooth else { return }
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
        guard linkMode == .bluetooth else { return }
        self.attested = attested
        if !attested {
            syncing = false
            return
        }
        guard !syncing, !inFlight, queue.isEmpty else { return }
        let previous = lastLinkUpAt
        lastLinkUpAt = Date()
        // Pull missed SMS after every reconnect (the Digit pushes recv once,
        // so an event sent while the BLE link was down would otherwise be lost).
        // Notify only messages newer than the previous successful connection.
        startSync(notifySince: previous == .distantPast ? nil : previous, auto: true)
    }

    func digitLink(_ link: DigitBleLink, line: String) {
        guard linkMode == .bluetooth, line.hasPrefix("SMS ") else { return }
        handle(line: line)
    }
}

extension SmsStore {
    private func lanStateChanged(_ connected: Bool, _ isAttested: Bool, _ status: String) {
        lanStatus = status
        guard linkMode == .wifi else { return }
        linkUp = connected
        if !connected {
            attested = false
            syncing = false
            return
        }
        attested = isAttested
        if !isAttested {
            syncing = false
        } else if sims.isEmpty && !inFlight && queue.isEmpty {
            enqueue("SIMS")
        }
    }
}
