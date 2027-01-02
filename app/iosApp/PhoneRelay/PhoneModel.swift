import AVFAudio
import AudioToolbox
import Combine
import Contacts
import Foundation
import UserNotifications
import UIKit
import os

private let relayLogger = Logger(subsystem: "com.labnexus.phonerelay", category: "relay")

/// Where a relayed call is answered. `.inApp` is the supported path: the SIM
/// phone is the phone, PhoneRelay is only a remote control, so the app must not
/// need CallKit (and must not pretend to be a VoIP client). `.system` is opt-in.
enum RelayCallUI: String, CaseIterable, Identifiable {
    case inApp
    case system

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inApp: return "In-app call screen"
        case .system: return "System call UI (CallKit)"
        }
    }

    var detail: String {
        switch self {
        case .inApp:
            return "Calls ring inside PhoneRelay. Always works, including sideloaded builds."
        case .system:
            return "Rings on the lock screen. Requires CallKit to be permitted for this signing profile."
        }
    }
}

enum RelayCallState: Equatable {
    case idle
    case incoming(String)
    case outgoing(String)
    case active(String)

    var number: String? {
        switch self {
        case .idle: nil
        case .incoming(let n), .outgoing(let n), .active(let n): n
        }
    }

    var isInCall: Bool {
        if case .idle = self { return false }
        return true
    }

    var isIncoming: Bool {
        if case .incoming = self { return true }
        return false
    }

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}

struct RecentCall: Identifiable, Equatable, Codable {
    let id: UUID
    let name: String?
    let number: String
    let date: Date
    let incoming: Bool
    var missed: Bool

    init(id: UUID = UUID(), name: String?, number: String, date: Date,
         incoming: Bool, missed: Bool = false) {
        self.id = id
        self.name = name
        self.number = number
        self.date = date
        self.incoming = incoming
        self.missed = missed
    }

    var displayName: String { name ?? number }
}

struct RelayContact: Identifiable, Hashable {
    let id: UUID
    let name: String
    let number: String
    /// System Contacts identifier, used to delete the real card.
    let contactIdentifier: String?

    init(id: UUID = UUID(), name: String, number: String, contactIdentifier: String? = nil) {
        self.id = id
        self.name = name
        self.number = number
        self.contactIdentifier = contactIdentifier
    }
}

final class PhoneModel: ObservableObject {
    @Published var number: String = ""
    @Published var callState: RelayCallState = .idle
    @Published var isMuted: Bool = false
    @Published var isSpeaker: Bool = false
    /// Saved earpiece volume (0.05â€“1.0). This is the value the user last set,
    /// and it is reused as the default on every call.
    @Published var earpieceVolume: Double = UserDefaults.standard.object(forKey: "bleEarpieceVolume") as? Double ?? 0.35 {
        didSet {
            UserDefaults.standard.set(earpieceVolume, forKey: "bleEarpieceVolume")
        }
    }
    /// Saved speaker volume (0.05â€“1.0), used when the call is on speaker.
    @Published var speakerVolume: Double = UserDefaults.standard.object(forKey: "bleSpeakerVolume") as? Double ?? 1.0 {
        didSet {
            UserDefaults.standard.set(speakerVolume, forKey: "bleSpeakerVolume")
        }
    }
    /// Which built-in dualRoute output channel reaches the earpiece.
    /// Channel 3 on iPhone SE 2; channel 2 on models with the opposite order.
    @Published var earpieceChannel: Int = UserDefaults.standard.object(forKey: "bleEarpieceChannel") as? Int ?? 3 {
        didSet {
            UserDefaults.standard.set(earpieceChannel, forKey: "bleEarpieceChannel")
            if bleActive { reapplyBleMaps("earpiece-channel") }
        }
    }

    @Published var recents: [RecentCall] = [] {
        didSet { persistRecents() }
    }
    private static let recentsKey = "phoneRelayRecents"

    private func persistRecents() {
        guard let data = try? JSONEncoder().encode(Array(recents.prefix(200))) else { return }
        UserDefaults.standard.set(data, forKey: Self.recentsKey)
    }

    private static func loadRecents() -> [RecentCall] {
        guard let data = UserDefaults.standard.data(forKey: Self.recentsKey),
              let decoded = try? JSONDecoder().decode([RecentCall].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(200))
    }

    @Published var contacts: [RelayContact] = []
    @Published var favorites: [RelayContact] = []

    func addFavorite(_ contact: RelayContact) {
        guard !favorites.contains(where: { $0.id == contact.id }) else { return }
        favorites.append(contact)
    }

    func removeFavorite(_ contact: RelayContact) {
        favorites.removeAll { $0.id == contact.id }
    }

    func isFavorite(_ contact: RelayContact) -> Bool {
        favorites.contains { $0.id == contact.id }
    }

    func toggleFavorite(_ contact: RelayContact) {
        if isFavorite(contact) {
            removeFavorite(contact)
        } else {
            addFavorite(contact)
        }
    }

    func updateContact(_ contact: RelayContact, name: String, number: String) {
        if let identifier = contact.contactIdentifier {
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
            ]
            do {
                guard let existing = try store.unifiedContact(withIdentifier: identifier, keysToFetch: keys)
                    .mutableCopy() as? CNMutableContact else { return }
                existing.givenName = name
                existing.familyName = ""
                existing.phoneNumbers = [
                    CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: number))
                ]
                let request = CNSaveRequest()
                request.update(existing)
                try store.execute(request)
            } catch {
                lastError = "Couldn't save the contact: \(error.localizedDescription)"
                return
            }
        }
        if let index = contacts.firstIndex(where: { $0.id == contact.id }) {
            contacts[index] = RelayContact(
                id: contact.id,
                name: name,
                number: number,
                contactIdentifier: contact.contactIdentifier
            )
        }
        loadContacts()
    }

    /// Adds a card to the phone's address book. Returns an error message, or
    /// nil when it was saved.
    @discardableResult
    func addContact(
        name: String,
        phone: String,
        email: String = "",
        url: String = "",
        address: String = "",
        birthday: String = "",
        note: String = ""
    ) -> String? {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .authorized || status == .limited else {
            return "Allow Contacts access to add this contact to the phone."
        }
        let contact = CNMutableContact()
        contact.givenName = name
        contact.phoneNumbers = [
            CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))
        ]
        if !email.isEmpty {
            contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: email as NSString)]
        }
        if !url.isEmpty {
            contact.urlAddresses = [CNLabeledValue(label: CNLabelHome, value: url as NSString)]
        }
        if !address.isEmpty {
            let postal = CNMutablePostalAddress()
            postal.street = address
            contact.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: postal)]
        }
        if let components = Self.birthdayComponents(birthday) {
            contact.birthday = components
        }
        if !note.isEmpty {
            notes[Self.numberKey(phone)] = note
            UserDefaults.standard.set(notes, forKey: Self.notesKey)
        }

        let request = CNSaveRequest()
        request.add(contact, toContainerWithIdentifier: nil)
        do {
            try CNContactStore().execute(request)
            loadContacts()
            return nil
        } catch {
            return "Couldn't add the contact: \(error.localizedDescription)"
        }
    }

    func note(for contact: RelayContact) -> String {
        notes[Self.numberKey(contact.number)] ?? ""
    }

    func systemContact(_ contact: RelayContact) -> CNContact? {
        guard let identifier = contact.contactIdentifier else { return nil }
        let keys: [CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPostalAddressesKey as CNKeyDescriptor,
            CNContactBirthdayKey as CNKeyDescriptor,
            CNContactUrlAddressesKey as CNKeyDescriptor,
        ]
        return try? CNContactStore().unifiedContact(withIdentifier: identifier, keysToFetch: keys)
    }

    private static func birthdayComponents(_ text: String) -> DateComponents? {
        let formats = ["yyyy-MM-dd", "MM/dd/yyyy", "dd/MM/yyyy"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) {
                return Calendar.current.dateComponents([.year, .month, .day], from: date)
            }
        }
        return nil
    }

    func deleteContact(_ contact: RelayContact) {
        if let identifier = contact.contactIdentifier {
            deleteSystemContact(identifier)
        }
        deletedContacts.insert(Self.contactKey(contact))
        UserDefaults.standard.set(Array(deletedContacts), forKey: Self.deletedKey)
        contacts.removeAll { $0.id == contact.id }
        favorites.removeAll { $0.id == contact.id }
    }

    /// Removes the card from the phone's address book (the id came from there).
    private func deleteSystemContact(_ identifier: String) {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .authorized || status == .limited else {
            lastError = "Allow Contacts access to delete the contact from the phone."
            return
        }
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [CNContactIdentifierKey as CNKeyDescriptor]
        do {
            let existing = try store.unifiedContact(withIdentifier: identifier, keysToFetch: keys)
            guard let mutable = existing.mutableCopy() as? CNMutableContact else { return }
            let request = CNSaveRequest()
            request.delete(mutable)
            try store.execute(request)
        } catch {
            lastError = "Couldn't delete the contact: \(error.localizedDescription)"
        }
    }

    func isBlocked(_ contact: RelayContact) -> Bool {
        blockedNumbers.contains(Self.numberKey(contact.number))
    }

    func toggleBlocked(_ contact: RelayContact) {
        let key = Self.numberKey(contact.number)
        if blockedNumbers.contains(key) {
            blockedNumbers.remove(key)
        } else {
            blockedNumbers.insert(key)
        }
        UserDefaults.standard.set(Array(blockedNumbers), forKey: Self.blockedKey)
    }

    private static func contactKey(_ contact: RelayContact) -> String {
        "\(contact.name)|\(numberKey(contact.number))"
    }

    private static func numberKey(_ number: String) -> String {
        number.filter(\.isNumber)
    }

    // MARK: - Relay state

    @Published private(set) var logLines: [String] = []
    @Published var lastError: String?

    /// Last structured CallKit failure (domain/code/userInfo). Shown in Relay
    /// settings so it can be screenshotted or shared without a debugger.
    @Published private(set) var callKitDiagnostic: String?

    @Published var callUI: RelayCallUI {
        didSet { UserDefaults.standard.set(callUI.rawValue, forKey: Self.callUIKey) }
    }

    /// Wi-Fi SIM phone link. Its SIMs appear in the keypad's SIM selector, and
    /// calls placed on them go over the local network.
    let lan = LanSimClient()
    private var cancellables = Set<AnyCancellable>()
    private var lanPollTimer: Timer?
    private var lanCallFinished = false
    private var lanMissedPolls = 0

    /// Which SIM to dial.
    @Published var selectedLanSubId: Int? {
        didSet {
            UserDefaults.standard.set(selectedLanSubId ?? -1, forKey: Self.lanSubIdKey)
        }
    }

    /// True while CallKit's own call screen owns the call (incoming calls).
    @Published private(set) var usingCallKit = false

    /// True while a LAN call is in progress (mute/speaker/end route to it).
    @Published private(set) var lanActive = false
    /// True while a call is carried over the Bluetooth link to the Digit.
    @Published private(set) var bleActive = false {
        didSet { BackgroundKeepAlive.shared.setCallAudioActive(bleActive) }
    }
    private var bleCallNumber: String?
    private var bleEngine: AVAudioEngine?
    private var blePlayer: AVAudioPlayerNode?
    private var bleConverter: AVAudioConverter?
    private var bleTapLogged = 0
    private var bleAudioRetry = 0
    private var bleStereoFormat: AVAudioFormat?
    private var bleTapInstalled = false
    private var bleAudioRecoveries = 0
    private var bleLastRecoveryAt: Date?
    /// Ends the call UI if the BLE link is lost mid-call and never returns.
    private var bleReconnectTimer: Timer?
    private var bleLastTapAt: Date?
    private var bleHfpZeroSince: Date?
    /// Last time far-end (SCO) audio was seen on the HFP input. Used as the
    /// third "call is really up" signal so the UI cannot stay on "Callingâ€¦"
    /// while the BLE control link is down.
    private var bleAudioSeenAt: Date?
    /// Time of HFP-input energy that is NOT strongly correlated with the
    /// built-in mic (i.e. real far-end audio, not iPhone mic loopback).
    private var bleCleanFarAudioAt: Date?
    /// Authoritative SCO state from the Digit (`STATE SCO_ON` / `SCO_OFF`).
    private var bleScoConfirmed = false
    /// Playback gate for the far-end HFP input (source 1). Remains false until
    /// SCO is confirmed or clean far-end audio is detected, so mic loopback can
    /// never be played into the iPhone speaker.
    private var bleFarAudioAllowed = false
    /// True once the HFP/SCO route was seen up during this call, so a later
    /// route disappearance means SCO closed even if the SLC stays connected.
    private var bleHfpWasUpForCall = false
    /// True when the user answered this incoming BLE call from the iPhone.
    /// If STATE ACTIVE arrives while this is still false, Digit answered it.
    private var bleAnswerRequestedLocally = false
    /// Debounce for duplicate dial taps that would otherwise start two calls.
    private var lastBleDialAt = Date.distantPast
    /// Last authoritative STATE line from the Digit. During outgoing/active calls
    /// the daemon re-sends DIALING/ACTIVE ~every 600 ms, so a silent control link
    /// can be detected even when CoreBluetooth has not fired didDisconnect yet.
    private var bleLastStateAt = Date.distantPast
    private var bleLastForceRecycleAt = Date.distantPast
    private var bleLayoutBadSince: Date?
    private var bleLastLayoutRebuildAt = Date.distantPast
    private var bleScoMapsApplied = false
    private var callKitAudioActive = false
    private var pendingCallKitConnected = false
    /// One-shot per call: set the system volume bar after the SCO is up.
    private var bleVolumeSetForCall = false
    private var bleWatchdogTimer: Timer?
    private var bleConfigObserver: NSObjectProtocol?
    private var bleLastConfigRestart: Date?
    private let bleAudioStartQueue = DispatchQueue(label: "com.labnexus.phonerelay.ble.audio-start", qos: .userInitiated)
    /// Engine teardown (removeTap/stop) runs here, never on the main thread:
    /// on iOS 27 AVAudioNodeTap::Uninitialize can block while HFP SCO is live.
    private let bleTeardownQueue = DispatchQueue(label: "com.labnexus.phonerelay.ble.audio-teardown", qos: .utility)
    private var bleEngineStarting = false
    private var bleLinkDownSince: Date?
    private var bleNoHfpHoldSince: Date?
    /// Keep retired AVAudioEngine/Player objects alive briefly and release
    /// them on the main thread. Letting the last AVAudioPlayerNode reference
    /// drop inside AVFAudio's RealtimeMessenger queue crashes in StopImpl()
    /// (dispatch_sync on the queue already owned by the current thread).
    private var bleRetiredAudio: [(engine: AVAudioEngine, player: AVAudioPlayerNode?)] = []
    private var bleEngineStartGeneration = 0
    private var bleConfigRestartWork: DispatchWorkItem?
    private var bleMinimalRebuildWork: DispatchWorkItem?
    private var bleConfigRestartTries = 0
    private var bleRouteObserver: NSObjectProtocol?
    /// True while the fallback 2-ch engine is running because AVAudioSession
    /// did not yet expose a BluetoothHFP route. The watchdog polls the route
    /// and rebuilds into the 4-ch dualRoute crossbar once HFP appears.
    private var bleMinimalEngine = false
    /// Whether the active output route includes the Bluetooth HFP pair. The
    /// crossbar sends iPhone mic audio only to that pair; when HFP disappears
    /// (route collapses to Speaker only) both sources must stay silent or the
    /// uplink mic is played back through the iPhone speaker.
    private var bleOutputHasHFP = false
    private var bleLastHfpProbe = Date.distantPast
    private var bleLastHfpState = ""
    private var lanCallId: String?
    /// After tapping Accept, the SIM phone needs a moment to report conn=1.
    /// Until this passes, a "not in call" poll must not end the call.
    private var lanAnswerGraceUntil: Date?
    /// When the current incoming ring started; very early declines are ignored.
    private var lanRingStartedAt: Date?
    /// After a VoIP push the relay link still has to connect; a poll that says
    /// "not in call" during that window must not dismiss the ring.
    private var lanPushRingUntil: Date?
    /// When the outgoing call UI appeared; early End taps are ignored.
    private var callViewArmedAt: Date?
    /// Rate limit for adopting a call that exists only on the SIM phone.
    private var adoptedCallAt = Date.distantPast
    /// After the user ends a call, the SIM phone keeps reporting inCall=1 for a
    /// second or two; never re-adopt the call we just ended.
    private var lanIgnoreAdoptUntil = Date.distantPast
    /// Bumped on every end/dial, so a delayed hangup confirmation cannot kill
    /// the call the user started in the meantime.
    private var hangupGeneration = 0

    private var lanReconnectTask: Task<Void, Never>?
    private var lanRetryTimer: Timer?
    private var lanRetryBusy = false
    private var lanRetryTickCount = 0
    private var authRefreshTask: Task<Void, Never>?
    private let notificationPresenter = NotificationPresenter()

    /// Re-checks the account against the database while the app is running, so
    /// a revoked or blocked account stops relaying without a relaunch.
    private func startAuthorizationRefresh() {
        authRefreshTask?.cancel()
        authRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard GoogleAuth.shared.isSignedIn || RelayAccess.shared.token != nil else {
                    RelayAccess.shared.forget()
                    continue
                }
                if RelayAccess.shared.token != nil {
                    await RelayAccess.shared.heartbeat()
                } else {
                    _ = await RelayAccess.shared.login()
                }
                guard !Task.isCancelled else { return }
                self.relayAccessChecked()
            }
        }
    }

    /// Reconnect in the background whenever the Wi-Fi link drops.
    private func scheduleLanReconnect() {
        guard RelayLinkMode.current == .wifi else { return }
        // Only while the account is signed in and the server still allows it.
        guard relayAuthorized else { return }
        guard let host = UserDefaults.standard.string(forKey: "lanSimHost"), !host.isEmpty else { return }
        lanReconnectTask?.cancel()
        lanReconnectTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, !lan.connected, relayAuthorized else { return }
            lan.connect(host: host)
        }
    }

    /// Fast, repeating reconnect: every second while the app is in the
    /// foreground, every five seconds in the background. If the saved host no
    /// longer answers, scan UDP 47603 and save the new IP.
    private func startLanRetryTimer() {
        lanRetryTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.lanRetryTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        lanRetryTimer = timer
    }

    private func lanRetryTick() {
        guard RelayLinkMode.current == .wifi else { return }
        lanRetryTickCount &+= 1
        let active = UIApplication.shared.applicationState == .active
        if !active && (lanRetryTickCount % 5) != 0 { return }
        guard authorizationVerified, relayAuthorized,
              !lan.connected, !lanRetryBusy else { return }

        let host = UserDefaults.standard.string(forKey: "lanSimHost") ?? ""
        if host.isEmpty {
            discoverAndConnectLan()
            return
        }
        lanRetryBusy = true
        lan.connect(host: host)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.lanRetryBusy = false
        }
    }

    private func discoverAndConnectLan() {
        guard RelayLinkMode.current == .wifi else { return }
        guard !lanRetryBusy else { return }
        lanRetryBusy = true
        lan.discover(timeout: 1.0) { [weak self] host in
            guard let self else { return }
            self.lanRetryBusy = false
            guard let host, !host.isEmpty, !self.lan.connected else { return }
            UserDefaults.standard.set(host, forKey: "lanSimHost")
            self.appendLog("discovered SIM phone at \(host)")
            self.lan.connect(host: host)
        }
    }

    /// Set once the account has been checked against the database (or the check
    /// could not be reached). Until then no relay link is opened, even if a
    /// cached grant says allowed.
    private var authorizationVerified = false

    /// The server has allowed this phone. The relay link is never opened
    /// without it.
    private var relayAuthorized: Bool {
        RelayAccess.shared.isAllowed
    }

    /// Opens the stored SIM-phone link if (and only if) relay is authorized.
    private func connectLanIfAllowed() {
        guard RelayLinkMode.current == .wifi else { return }
        guard authorizationVerified, relayAuthorized else { return }
        guard let host = UserDefaults.standard.string(forKey: "lanSimHost"), !host.isEmpty,
              !lan.connected else { return }
        lan.connect(host: host)
    }

    /// Called after the account was checked (Settings sign-in/check access, a
    /// foreground refresh, the periodic heartbeat): connect or disconnect to
    /// match the database's answer.
    func relayAccessChecked() {
        authorizationVerified = true
        if relayAuthorized {
            Task { @MainActor in
                await RelayAccess.shared.ensureLanToken()
                self.connectLanIfAllowed()
            }
        } else {
            dropLanAuthorization()
        }
    }

    /// Authorization went away (sign out, revoked, blocked): drop the call and
    /// the relay link. Nothing may stay connected without it.
    private func dropLanAuthorization() {
        appendLog("dropLanAuthorization: allowed=false")
        lanReconnectTask?.cancel()
        lanReconnectTask = nil
        if lanActive || callState.isInCall {
            if lanActive { lan.hangup() }
            appendLog("relay authorization lost; ending the call")
            resetCall()
        }
        if lan.connected {
            appendLog("relay authorization lost; disconnecting the SIM phone")
        }
        lan.disconnect()
    }

    /// Set when a call becomes active; drives the in-call timer.
    @Published private(set) var callStartedAt: Date?

    /// Where diagnostics are POSTed. The app writes to a queue first, so a wrong
    /// address only delays delivery; it never loses the log.
    @Published var uploadEndpoint: String {
        didSet { UserDefaults.standard.set(uploadEndpoint, forKey: Self.uploadEndpointKey) }
    }
    @Published private(set) var lastUploadLocal: String?
    @Published private(set) var lastUploadNtfy: String?

    private static let callUIKey = "relayCallUI"
    private static let uploadEndpointKey = "diagnosticsEndpoint"
    private static let lanSubIdKey = "lanSimSubId"
    private static let notesKey = "contactNotes"
    @Published private(set) var notes: [String: String] = [:]

    private static let blockedKey = "blockedNumbers"
    private static let deletedKey = "deletedContacts"
    private static let defaultUploadEndpoint = "https://quarters-computer-cam-eventually.trycloudflare.com/api/logs"
    private static let ntfyTopic = "phonerelay-diag-9f2c71b4"

    private let callKit = CallKitManager()
    private let uploader = DiagnosticsUploader()
    private let ntfy = NtfyPublisher(topic: PhoneModel.ntfyTopic)
    private var lastUploadAt = Date.distantPast
    private var lastEvent: String?
    private var lastEventAt = Date.distantPast

    private var pendingIncomingNumber: String?
    @Published var showDeviceTypePrompt = false
    private var pendingDialNumber: String?
    private var pendingPromptedPeripheralID: String?

    /// Logs are appended to Documents so a crash, a force-quit, or the app being
    /// killed mid-call does not erase the evidence.
    private let logFileURLOnDisk: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("PhoneRelay-connection.log")
    }()
    private var logHandle: FileHandle?

    init() {
        blockedNumbers = Set(UserDefaults.standard.stringArray(forKey: Self.blockedKey) ?? [])
        notes = UserDefaults.standard.dictionary(forKey: Self.notesKey) as? [String: String] ?? [:]
        deletedContacts = Set(UserDefaults.standard.stringArray(forKey: Self.deletedKey) ?? [])
        recents = Self.loadRecents()
        let storedLanSub = UserDefaults.standard.integer(forKey: Self.lanSubIdKey)
        selectedLanSubId = storedLanSub > 0 ? storedLanSub : nil
        // The relay rings on the system call screen: CallKit is what gives
        // lock-screen answering, CarPlay and headset buttons.
        callUI = .system
        if let stored = UserDefaults.standard.string(forKey: Self.uploadEndpointKey),
           stored.contains("192.168.31.100") {
            // One-time migration off the old LAN endpoint.
            uploadEndpoint = Self.defaultUploadEndpoint
        } else {
            uploadEndpoint = UserDefaults.standard.string(forKey: Self.uploadEndpointKey)
                ?? Self.defaultUploadEndpoint
        }
        restoreLogFromDisk()
        callKit.delegate = self
        RelayLinkManager.shared.delegate = self
        PushManager.shared.onPush = { [weak self] number in
            self?.handleVoipPush(number)
        }
        PushManager.shared.start()
        WatchdogNotification.shared.start()
        // Create the BLE central in the launch path (not on view appear) so
        // Core Bluetooth state restoration can deliver willRestoreState when
        // iOS relaunches us in the background after termination.
        if RelayLinkMode.current == .bluetooth {
            RelayLinkManager.shared.start()
        }

        // Republish the LAN link so keypad/relay views follow it, and bring it
        // up on launch if a SIM phone was used before. The link is kept up
        // automatically: it reconnects whenever it drops.
        lan.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        lan.$connected
            .dropFirst()
            .sink { [weak self] connected in
                if connected {
                    Task {
                        await RelayAccess.shared.heartbeat(
                            moduleKeyId: self?.lan.moduleKeyId,
                            moduleFp: self?.lan.moduleFingerprint
                        )
                    }
                    self?.lanReconnectTask?.cancel()
                } else {
                    self?.scheduleLanReconnect()
                }
            }
            .store(in: &cancellables)
        lan.onIncomingCall = { [weak self] number in
            self?.handleLanIncoming(number)
        }
        lan.onStateChange = { [weak self] in
            guard let self else { return }
            // A call can exist on the SIM phone while this app shows nothing
            // (it dialled just as the app ended the previous call, or the app
            // was restarted mid-call). Show it rather than leaving the line
            // stuck with no way to end it.
            if !self.lanActive, self.callState == .idle, self.lan.inCall {
                self.adoptSimCall()
                return
            }
            guard self.lanActive else { return }
            self.syncLanCallState()
        }
        // Signing out or losing access clears the snapshot, which disconnects
        // the SIM phone immediately. Gaining access reconnects it.
        RelayAccess.shared.$snapshot
            .map(\.allowed)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] allowed in
                guard let self else { return }
                if !allowed { self.dropLanAuthorization() }
            }
            .store(in: &cancellables)
        UNUserNotificationCenter.current().delegate = notificationPresenter
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        Task { @MainActor in
            // A cached "allowed" from an earlier session must not survive a
            // sign-out, a token expiry or an app relaunch without a session.
            if !GoogleAuth.shared.isSignedIn && RelayAccess.shared.token == nil {
                RelayAccess.shared.forget()
            }
        }
        startAuthorizationRefresh()
        uploader.onLog = { [weak self] message in
            DispatchQueue.main.async {
                self?.appendLog("upload: \(message)")
            }
        }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            if !granted {
                DispatchQueue.main.async {
                    self?.lastError = "Microphone permission is required for relayed calls."
                }
            }
        }
        // Bluetooth is not part of the product: the relay runs over Wi-Fi.
        appendLog(
            "PhoneRelay \(Self.appVersion) (\(Self.appBuild)) on iOS "
                + "\(UIDevice.current.systemVersion); call UI=\(callUI.title)"
        )
        appendLog("diagnostics endpoint \(uploadEndpoint); \(uploader.queuedCount) queued")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.uploadDiagnostics(event: "launch")
        }
        loadContacts()
        startLanRetryTimer()
    }

    deinit {
        lanRetryTimer?.invalidate()
        try? logHandle?.close()
    }

    // MARK: - UI actions

    func append(_ digit: String) {
        guard number.count < 32 else { return }
        number += digit
    }

    func backspace() {
        guard !number.isEmpty else { return }
        number.removeLast()
    }

    func placeCall() {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        placeCall(trimmed)
    }

    func placeCall(_ number: String) {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if blockedNumbers.contains(Self.numberKey(trimmed)) {
            lastError = "This contact is blocked."
            return
        }

        // Bluetooth mode: the Digit owns the SIM and the HFP audio route.
        if RelayLinkMode.current == .bluetooth {
            guard RelayLinkManager.shared.isReady else {
                lastError = "The Digit is not connected over Bluetooth."
                return
            }
            // iOS does not expose the Bluetooth "Device Type" setting through a
            // public API, so we cannot read whether it is Headphone. Instead we
            // prompt once per paired peripheral before the first call.
            let pairingID = RelayLinkManager.shared.connectedPeripheralID ?? "unknown"
            let confirmedID = UserDefaults.standard.string(forKey: "bleDeviceTypeConfirmedID")
            if confirmedID != pairingID {
                pendingDialNumber = trimmed
                pendingPromptedPeripheralID = pairingID
                showDeviceTypePrompt = true
                return
            }
            placeBleCall(trimmed)
            return
        }

        // A SIM on the Wi-Fi SIM phone: dial it over the local network. With a
        // single SIM the keypad need not ask which one.
        if selectedLanSubId == nil, lan.connected, let first = lan.sims.first {
            selectedLanSubId = first.subId
        }
        if let subId = selectedLanSubId {
            guard RelayAccess.shared.isAllowed else {
            lastError = "Relay isn't enabled for this account."
                return
            }
            guard lan.connected else {
                lastError = "The Wi-Fi SIM phone is not connected."
                return
            }
            placeLanCall(trimmed, subId: subId)
            return
        }

        lastError = "The Wi-Fi SIM phone is not connected."
    }

    /// iOS does not expose the Bluetooth Device Type setting, so this is a
    /// best-effort gate: the call is NOT placed when the reminder is shown.
    /// Tapping OK records the acknowledgement; the user must then place the
    /// call again (after checking Settings).
    func acknowledgeDeviceTypePrompt() {
        if let id = pendingPromptedPeripheralID {
            UserDefaults.standard.set(id, forKey: "bleDeviceTypeConfirmedID")
        }
        pendingDialNumber = nil
        pendingPromptedPeripheralID = nil
        showDeviceTypePrompt = false
    }

    // MARK: - Bluetooth calls

    /// `startEngine: false` only prepares the dualRoute category before
    /// CallKit activates the call. Starting the engine while dialling opens a
    /// SCO that iOS drops at the connected transition, leaving the input tap
    /// stale; the engine is created once, on STATE ACTIVE, against the final
    /// route instead.
    private func configureBleAudio(startEngine: Bool = true) {
        let session = AVAudioSession.sharedInstance()
        if #available(iOS 26.2, *) {
            let mode = AVAudioSession.Mode(rawValue: "AVAudioSessionModeDualRoute")
            try? session.setCategory(.multiRoute, mode: mode, options: [.allowBluetooth])
        } else {
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth])
        }
        if !startEngine {
            appendLog("BLE category prepared; engine deferred until ACTIVE")
            return
        }
        if bleEngineStarting {
            appendLog("BLE audio engine start already in progress")
            return
        }
        try? session.setActive(true)
        appendLog("BLE local output: \(isSpeaker ? "speaker" : "earpiece ch \(earpieceChannel)")")
        let hasHFP = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
        bleOutputHasHFP = session.currentRoute.outputs.contains { $0.portType == .bluetoothHFP }
        if hasHFP { bleHfpWasUpForCall = true }
        let avail = (session.availableInputs ?? []).map { $0.portType.rawValue }.joined(separator: ",")
        appendLog("BLE audio: \(CallKitDiagnostics.audioSessionDescription) hfp=\(hasHFP) availIn=[\(avail)]")
        bleAudioRetry = 0
        // Start the engine even when the HFP route is not visible yet. The
        // engine's input I/O is what makes iOS open the HFP SCO; waiting for
        // hfp=true first deadlocks the route. When the HFP port appears, the
        // configuration observer rebuilds this into the 4-channel crossbar.
        startBleEngine()
        // Request HFSCO only after the engine and 4ch route are actually ready.
        if bleActive, (callKitAudioActive || !usingCallKit), callState.isInCall, bleEngine != nil {
            reapplyBleMaps("configured")
            if !requestBleHfScoIfReady("configured") {
                appendLog("BLE audio configured; waiting for valid 4ch HFP layout before HFSCO")
            }
        }
    }

    /// The crossbar is only valid for the 4-channel dualRoute layout that
    /// contains BOTH built-in mic and BluetoothHFP input plus HFP+Speaker
    /// output. Any 2-channel/partial route must never receive a channel map
    /// (a [0,0] map would route the iPhone mic straight to the speaker).
    private func bleRouteLayoutReady() -> Bool {
        let session = AVAudioSession.sharedInstance()
        let inputs = session.currentRoute.inputs
        let outputs = session.currentRoute.outputs
        guard inputs.contains(where: { $0.portType == .builtInMic }),
              inputs.contains(where: { $0.portType == .bluetoothHFP }),
              outputs.contains(where: { $0.portType == .bluetoothHFP }),
              let engine = bleEngine else { return false }
        let hwInCh = max(Int(engine.inputNode.inputFormat(forBus: 0).channelCount),
                         session.maximumInputNumberOfChannels)
        guard bleInputMap(hardwareChannels: hwInCh) != nil else { return false }
        if let iau = engine.inputNode.audioUnit {
            let inCh = auChannels(iau, scope: kAudioUnitScope_Input, bus: 1)
            guard inCh == 2 else { return false }
        }
        guard let au = engine.outputNode.audioUnit else { return false }
        let outCh = auChannels(au, scope: kAudioUnitScope_Output, bus: 0)
        let playerCh = auChannels(au, scope: kAudioUnitScope_Input, bus: 0)
        return outCh >= 4 && playerCh >= 2
    }

    @discardableResult
    private func requestBleHfScoIfReady(_ reason: String) -> Bool {
        guard bleActive, callState.isInCall, bleEngine != nil, !bleMinimalEngine,
              bleRouteLayoutReady() else { return false }
        let sent = RelayLinkManager.shared.hfSco()
        if sent {
            appendLog("HFSCO requested (\(reason))")
        } else {
            appendLog("HFSCO not sent (\(reason)): BLE link not ready")
        }
        return true
    }

    /// Called only after authoritative SCO_ON from the Digit or clean
    /// uncorrelated far-end audio. Applies the 4ch crossbar and volume once.
    private func activateBleScoAudio(_ reason: String) {
        guard bleActive, callState.isInCall, bleEngine != nil, !bleMinimalEngine else { return }
        guard bleRouteLayoutReady() else {
            appendLog("BLE SCO audio (\(reason)) deferred: route layout is not 4ch mic+HFP")
            return
        }
        bleFarAudioAllowed = true
        if !bleScoMapsApplied {
            bleScoMapsApplied = true
            reapplyBleMaps(reason)
        }
        if !bleVolumeSetForCall {
            bleVolumeSetForCall = true
            let v = Float(isSpeaker ? speakerVolume : earpieceVolume)
            SystemVolume.shared.set(v)
            appendLog("BLE SCO audio confirmed (\(reason)) -> system volume \(Int((Double(v) * 100).rounded()))% (\(isSpeaker ? "speaker" : "earpiece"))")
        }
    }

    /// dualRoute's built-in side is exposed as a 2-channel stereo pair. The
    /// earpiece is one of those channels (channel 3 on iPhone SE 2, channel 2 on
    /// some models), so the crossbar can route the far end to the earpiece
    /// alone and leave the bottom speaker silent. The user can calibrate the
    /// channel from Settings after running the loopback channel test.
    private func startBleEngine() {
        guard bleEngine == nil, !bleEngineStarting else { return }
        let engine = AVAudioEngine()
        bleConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.bleActive, self.callState.isInCall else { return }
            self.scheduleBleConfigRestart()
        }
        bleRouteObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.bleActive, self.callState.isInCall, self.bleMinimalEngine else { return }
            self.scheduleBleMinimalRebuild()
        }
        let input = engine.inputNode
        let outFormat = engine.outputNode.outputFormat(forBus: 0)
        let totalCh = Int(outFormat.channelCount)
        if totalCh < 4 {
            startMinimalBleEngine(engine: engine, outFormat: outFormat)
            return
        }
        let session = AVAudioSession.sharedInstance()
        let hwInFormat = input.inputFormat(forBus: 0)
        let hwInCh = max(Int(hwInFormat.channelCount), session.maximumInputNumberOfChannels)
        appendLog("BLE ports in=" + session.currentRoute.inputs.map { "\($0.portType.rawValue)x\($0.channels?.count ?? -1)" }.joined(separator: ",")
            + " out=" + session.currentRoute.outputs.map { "\($0.portType.rawValue)x\($0.channels?.count ?? -1)" }.joined(separator: ",")
            + " hwInCh=\(hwInCh)")

        // ---- INPUT: [built-in mic, HFP] ----
        guard let inMap = bleInputMap(hardwareChannels: hwInCh) else {
            appendLog("BLE inMap: built-in mic/HFP port missing")
            return
        }
        if let iau = input.audioUnit { setBleInputMap(iau, inMap, reason: "pre") }

        // ---- OUTPUT: stereo stream into the engine, crossbar in the map ----
        let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: outFormat.sampleRate,
                                         channels: 2, interleaved: false)!
        let player = AVAudioPlayerNode()
        engine.attach(player)
        // Direct player -> output unit. mainMixerNode upmixes the stereo
        // stream to both device pairs and defeats the crossbar channel map.
        engine.connect(player, to: engine.outputNode, format: stereoFormat)

        bleStereoFormat = stereoFormat
        installBleInputTap(engine: engine, player: player, stereoFormat: stereoFormat, reason: "initial")
        finishBleEngineStart(engine: engine, player: player, outFormat: outFormat,
                             totalCh: totalCh, minimal: false, stereoFormat: stereoFormat)
    }

    /// Minimal engine used before the HFP port is exposed. Starting the input
    /// and output I/O is what makes iOS open the HFP SCO; waiting for
    /// `hfp=true` before starting deadlocks the route. The configuration
    /// observer rebuilds this into the 4-channel crossbar when HFP appears.
    private func startMinimalBleEngine(engine: AVAudioEngine, outFormat: AVAudioFormat) {
        let input = engine.inputNode
        let hwFormat = input.inputFormat(forBus: 0)
        let stereoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: outFormat.sampleRate,
                                         channels: 2, interleaved: false)!
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.outputNode, format: stereoFormat)

        if hwFormat.sampleRate > 0, hwFormat.channelCount > 0 {
            let tapChannels = AVAudioChannelCount(max(1, min(2, Int(hwFormat.channelCount))))
            if let tapFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: hwFormat.sampleRate,
                                             channels: tapChannels, interleaved: false) {
                input.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] _, _ in
                    self?.bleLastTapAt = Date()
                }
                bleTapInstalled = true
            }
        }

        finishBleEngineStart(engine: engine, player: player, outFormat: outFormat,
                             totalCh: Int(outFormat.channelCount), minimal: true,
                             stereoFormat: stereoFormat)
    }

    /// Starts AVAudioEngine on a background queue so a slow start cannot freeze
    /// the main thread (BLE STATE/CallKit/UI). All engine mutations and the
    /// post-start map reapply still happen on the main thread.
    private func finishBleEngineStart(engine: AVAudioEngine, player: AVAudioPlayerNode,
                                      outFormat: AVAudioFormat, totalCh: Int,
                                      minimal: Bool, stereoFormat: AVAudioFormat) {
        bleEngineStarting = true
        bleEngineStartGeneration &+= 1
        let gen = bleEngineStartGeneration
        bleAudioStartQueue.async { [weak self] in
            var startError: Error?
            do { try engine.start() } catch { startError = error }
            DispatchQueue.main.async { [weak self] in
                guard let self else { engine.stop(); return }
                guard gen == self.bleEngineStartGeneration, self.bleActive else {
                    engine.stop()
                    return
                }
                self.bleEngineStarting = false
                if let startError {
                    if self.bleTapInstalled {
                        self.bleTapInstalled = false
                        self.bleTeardownQueue.async { [weak self] in
                            withExtendedLifetime(player) {
                                engine.inputNode.removeTap(onBus: 0)
                            }
                            DispatchQueue.main.async {
                                self?.retireBleAudio(engine, player)
                            }
                        }
                    }
                    let prefix = minimal ? "BLE minimal engine failed: " : "BLE audio engine failed: "
                    self.appendLog(prefix + startError.localizedDescription)
                    return
                }
                if !minimal {
                    // AVAudioEngine initialises the output unit during start(), which
                    // resets a map set beforehand. Apply and verify it now, before any
                    // tap buffer is played.
                    self.reapplyBleMaps(on: engine, reason: "post-start")
                }
                player.play()
                self.bleEngine = engine
                self.blePlayer = player
                self.bleStereoFormat = stereoFormat
                if minimal {
                    self.bleMinimalEngine = true
                    self.bleLastHfpProbe = Date.distantPast
                    self.bleLastHfpState = ""
                    self.appendLog("BLE minimal engine started (out \(outFormat.channelCount)ch); waiting for HFP route")
                } else {
                    self.bleMinimalEngine = false
                    let rate = engine.inputNode.inputFormat(forBus: 0).sampleRate
                    self.appendLog("BLE audio engine started (in=\(rate)Hz/2ch out=\(outFormat.sampleRate)Hz/\(totalCh)ch, post-start crossbar)")
                }
                self.bleLastTapAt = Date()
                self.bleHfpZeroSince = nil
                self.startBleWatchdog()
                if self.bleActive, (self.callKitAudioActive || !self.usingCallKit), self.callState.isInCall {
                    self.reapplyBleMaps("configured")
                    if !self.requestBleHfScoIfReady("engine-ready") {
                        self.appendLog("BLE audio engine ready but 4ch HFP layout not ready; waiting before HFSCO")
                    }
                    if self.bleScoConfirmed {
                        self.activateBleScoAudio("engine-ready")
                    }
                }
            }
        }
    }

    /// Debounce engine-configuration rebuilds. During the connected transition
    /// iOS can briefly drop the BluetoothHFP route; rebuilding immediately used
    /// to fall back to the minimal engine and then rebuild a second time when
    /// HFP returned. Wait up to ~4 s for HFP to settle first.
    private func scheduleBleConfigRestart(delay: TimeInterval = 0.8) {
        bleConfigRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.bleActive, self.callState.isInCall else { return }
            if self.bleRestarting || self.bleEngineStarting {
                self.scheduleBleConfigRestart(delay: 0.5)
                return
            }
            let session = AVAudioSession.sharedInstance()
            let hasHFP = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
                || (session.availableInputs ?? []).contains { $0.portType == .bluetoothHFP }
            if !self.bleMinimalEngine && !hasHFP && self.bleConfigRestartTries < 8 {
                self.bleConfigRestartTries += 1
                self.scheduleBleConfigRestart(delay: 0.5)
                return
            }
            let now = Date()
            if let last = self.bleLastConfigRestart, now.timeIntervalSince(last) < 1.0 {
                self.scheduleBleConfigRestart(delay: 0.5)
                return
            }
            self.bleConfigRestartTries = 0
            self.bleLastConfigRestart = now
            if hasHFP, !self.bleMinimalEngine, let engine = self.bleEngine {
                self.appendLog("BLE engine configuration changed -> resuming engine (hfp=true)")
                self.resumeBleEngine(engine, reason: "config-restart")
                return
            }
            self.appendLog("BLE engine configuration changed -> rebuilding for SCO (hfp=\(hasHFP))")
            self.restartBleAudio()
        }
        bleConfigRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Resume the existing engine after a temporary route/configuration blip
    /// without removing its tap or tearing it down on the main thread.
    private func resumeBleEngine(_ engine: AVAudioEngine, reason: String) {
        guard bleEngine === engine, bleActive else { return }
        if bleEngineStarting { return }
        bleEngineStarting = true
        bleEngineStartGeneration &+= 1
        let gen = bleEngineStartGeneration
        bleAudioStartQueue.async { [weak self] in
            var startError: Error?
            if !engine.isRunning {
                do { try engine.start() } catch { startError = error }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard gen == self.bleEngineStartGeneration, self.bleActive, self.bleEngine === engine else { return }
                self.bleEngineStarting = false
                if let startError {
                    self.appendLog("BLE engine resume failed: \(startError.localizedDescription)")
                    self.restartBleAudio()
                    return
                }
                if let p = self.blePlayer, !p.isPlaying { p.play() }
                self.reapplyBleMaps(on: engine, reason: reason)
                self.bleLastTapAt = Date()
                self.appendLog("BLE audio engine resumed (\(reason))")
            }
        }
    }

    /// Debounce the minimal-engine -> 4-channel rebuild when HFP appears.
    private func scheduleBleMinimalRebuild() {
        bleMinimalRebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.bleActive, self.callState.isInCall, self.bleMinimalEngine else { return }
            if self.bleRestarting || self.bleEngineStarting {
                self.scheduleBleMinimalRebuild()
                return
            }
            let session = AVAudioSession.sharedInstance()
            let hasHFP = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
            let availHFP = (session.availableInputs ?? []).contains { $0.portType == .bluetoothHFP }
            self.appendLog("BLE route changed while waiting for HFP: route=\(hasHFP) avail=\(availHFP)")
            guard hasHFP || availHFP else { return }
            let now = Date()
            if let last = self.bleLastConfigRestart, now.timeIntervalSince(last) < 1.0 {
                self.scheduleBleMinimalRebuild()
                return
            }
            self.bleLastConfigRestart = now
            self.appendLog("BLE HFP route appeared -> rebuilding for SCO")
            self.restartBleAudio()
        }
        bleMinimalRebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// (Re)install the input tap against the *current* input format. The tap
    /// must be rebuilt when CallKit activates the call and the HFP SCO route
    /// replaces the built-in mic; keeping the old tap is why it delivered one
    /// buffer and then went permanently silent.
    private func installBleInputTap(engine: AVAudioEngine, player: AVAudioPlayerNode,
                                    stereoFormat: AVAudioFormat, reason: String) {
        let input = engine.inputNode
        if bleTapInstalled {
            input.removeTap(onBus: 0)
            bleTapInstalled = false
        }
        let hwFormat = input.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            appendLog("BLE tap \(reason): no valid input format")
            return
        }
        let tapChannels = AVAudioChannelCount(max(1, min(2, Int(hwFormat.channelCount))))
        guard let tapFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: hwFormat.sampleRate,
                                            channels: tapChannels, interleaved: false) else {
            appendLog("BLE tap \(reason): bad input format")
            return
        }
        let converter = AVAudioConverter(from: tapFormat, to: stereoFormat)
        bleTapLogged = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self, weak player] buffer, _ in
            guard let self, let converter, let player else { return }
            // Liveness must update on EVERY buffer: at 16 kHz HFP, 50 buffers is
            // ~3 s, which made the watchdog think the tap had died.
            self.bleLastTapAt = Date()
            // Far-end (SCO) activity, checked on every buffer. Correlate ch1
            // (HFP input) with ch0 (built-in mic) so an iPhone mic loopback is
            // not mistaken for real far-end audio.
            if buffer.format.channelCount > 1, let d = buffer.floatChannelData {
                let n = Int(buffer.frameLength)
                let step = max(1, n / 96)
                var sum1: Float = 0, a00: Float = 0, a11: Float = 0, a01: Float = 0
                var cnt = 0
                var j = 0
                while j < n {
                    let x = d[0][j], y = d[1][j]
                    sum1 += abs(y); a00 += x * x; a11 += y * y; a01 += x * y
                    cnt += 1; j += step
                }
                if cnt > 0, sum1 / Float(cnt) > 0.0025 {
                    let now = Date()
                    self.bleAudioSeenAt = now
                    let corr = abs(a01) / (sqrt(a00 * a11) + 1e-12)
                    if corr < 0.65 { self.bleCleanFarAudioAt = now }
                }
            }
            if self.bleTapLogged % 50 == 0, let data = buffer.floatChannelData {
                let n = Int(buffer.frameLength)
                var s0: Float = 0, s1: Float = 0
                var count = 0
                var i = 0
                while i < n { s0 += abs(data[0][i]); if buffer.format.channelCount > 1 { s1 += abs(data[1][i]) }; count += 1; i += 8 }
                let c = Float(max(count, 1))
                let r0 = s0 / c, r1 = s1 / c
                DispatchQueue.main.async {
                    self.appendLog("tap rms ch0=\(r0) ch1=\(r1) ch=\(buffer.format.channelCount)")
                    self.noteBleHfpLevel(r1)
                }
            }
            self.bleTapLogged += 1

            if buffer.format.sampleRate == stereoFormat.sampleRate {
                self.scheduleBleStereo(src: buffer, player: player, format: stereoFormat)
                return
            }

            let ratio = stereoFormat.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let mid = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            let block: AVAudioConverterInputBlock = { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            converter.convert(to: mid, error: &error, withInputFrom: block)
            if let error {
                DispatchQueue.main.async { self.appendLog("converter error: \(error.localizedDescription)") }
                return
            }
            guard mid.frameLength > 0 else { return }
            self.scheduleBleStereo(src: mid, player: player, format: stereoFormat)
        }
        bleTapInstalled = true
        bleConverter = converter
        bleLastTapAt = Date()
        appendLog("BLE tap installed \(reason) in=\(hwFormat.sampleRate)Hz/\(hwFormat.channelCount)ch")
    }

    /// Rebuild the tap shortly after a route transition. The engine itself is
    /// kept running so the Digit keeps the same SCO (and its one-shot HAL
    /// route); only the tap is replaced.
    private func scheduleBleTapReinstall(_ reason: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.bleActive, let engine = self.bleEngine,
                  let player = self.blePlayer, let fmt = self.bleStereoFormat else { return }
            self.installBleInputTap(engine: engine, player: player, stereoFormat: fmt, reason: reason)
        }
    }

    /// Build the input map from the hardware channel count, not just the
    /// port's advertised count. currentRoute sometimes reports one channel
    /// for the built-in mic while the hardware exposes the second mic too;
    /// [0,1] then captures two iPhone mics and silently drops the HFP far end
    /// (which sits one channel further right). Any undeclared channels belong
    /// to the first (built-in mic) port.
    private func bleInputMap(hardwareChannels: Int) -> [Int32]? {
        let session = AVAudioSession.sharedInstance()
        var ports: [(type: AVAudioSession.Port, channels: Int)] = []
        for p in session.currentRoute.inputs {
            ports.append((p.portType, p.channels?.count ?? 1))
        }
        var declared = ports.reduce(0) { $0 + $1.channels }
        if declared < hardwareChannels, !ports.isEmpty {
            ports[0].channels += hardwareChannels - declared
            declared = hardwareChannels
        }
        var offset = 0
        var mic: Int32?
        var hfp: Int32?
        for p in ports {
            if p.type == .builtInMic, mic == nil { mic = Int32(offset) }
            if p.type == .bluetoothHFP, hfp == nil { hfp = Int32(offset) }
            offset += p.channels
        }
        guard let mic, let hfp else { return nil }
        return [mic, hfp]
    }

    /// Tone-test verified dualRoute order: HFP pair 0/1 first, speaker pair
    /// 2/3 second. HFP gets source 0 (iPhone mic / uplink), speaker gets
    /// source 1 (far end / headset mic). Source indices refer to the stereo
    /// player stream.
    private func bleCrossbarMap(_ channels: Int) -> [Int32] {
        var map = [Int32](repeating: -1, count: channels)
        // Verified dualRoute global output order: HFP pair 0/1 first, built-in
        // speaker pair 2/3 second. HFP carries the iPhone mic (source 0) to the
        // Digit; built-in carries the far end (source 1).
        if channels > 0 { map[0] = 0 }
        if channels > 1 { map[1] = 0 }
        if isSpeaker {
            if channels > 2 { map[2] = 1 }
            if channels > 3 { map[3] = 1 }
        } else {
            let ch = (earpieceChannel == 2) ? 2 : 3
            if channels > ch { map[ch] = 1 }
        }
        return map
    }

    private func setBleInputMap(_ au: AudioUnit, _ map: [Int32], reason: String) {
        let st = map.withUnsafeBufferPointer { buf in
            AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                 kAudioUnitScope_Input, 1,
                                 buf.baseAddress,
                                 UInt32(buf.count * MemoryLayout<Int32>.size))
        }
        var read = [Int32](repeating: -2, count: map.count)
        var size = UInt32(read.count * MemoryLayout<Int32>.size)
        let gst = read.withUnsafeMutableBufferPointer { buf in
            AudioUnitGetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                 kAudioUnitScope_Input, 1,
                                 buf.baseAddress!, &size)
        }
        appendLog("BLE inMap \(reason) \(map) st=\(st) get=\(gst) read=\(read)")
    }

    private func setBleOutputMap(_ au: AudioUnit, _ map: [Int32], reason: String) {
        // Hard guard: a map whose length does not match the unit's output
        // channel count corrupts the multichannel mixer (EXC_BAD_ACCESS).
        // Also never touch a 2-channel partial route: only the verified 4ch
        // dualRoute crossbar layout is safe.
        let outCh = auChannels(au, scope: kAudioUnitScope_Output, bus: 0)
        guard outCh >= 4, map.count == outCh else {
            appendLog("BLE outMap rejected \(reason): map=\(map.count) au=\(outCh) (need 4ch dualRoute)")
            return
        }
        var setMap = map
        let st = setMap.withUnsafeMutableBufferPointer { buf in
            AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                 kAudioUnitScope_Output, 0,
                                 buf.baseAddress,
                                 UInt32(buf.count * MemoryLayout<Int32>.size))
        }
        var read = [Int32](repeating: -2, count: map.count)
        var size = UInt32(read.count * MemoryLayout<Int32>.size)
        let gst = read.withUnsafeMutableBufferPointer { buf in
            AudioUnitGetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                 kAudioUnitScope_Output, 0,
                                 buf.baseAddress!, &size)
        }
        appendLog("BLE outMap \(reason) set=\(map) st=\(st) get=\(gst) read=\(read)")
        if gst != 0 || read != map {
            var globalMap = map
            let st2 = globalMap.withUnsafeMutableBufferPointer { buf in
                AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                     kAudioUnitScope_Global, 0,
                                     buf.baseAddress,
                                     UInt32(buf.count * MemoryLayout<Int32>.size))
            }
            var read2 = [Int32](repeating: -2, count: map.count)
            var size2 = UInt32(read2.count * MemoryLayout<Int32>.size)
            let g2 = read2.withUnsafeMutableBufferPointer { buf in
                AudioUnitGetProperty(au, kAudioOutputUnitProperty_ChannelMap,
                                     kAudioUnitScope_Global, 0,
                                     buf.baseAddress!, &size2)
            }
            appendLog("BLE outMap \(reason) global st=\(st2) get=\(g2) read=\(read2)")
        }
    }

    /// Channel count of an audio unit's stream format. Returns -1 on error.
    private func auChannels(_ au: AudioUnit, scope: AudioUnitScope, bus: UInt32) -> Int {
        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let st = AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat,
                                      scope, bus, &fmt, &size)
        return st == 0 ? Int(fmt.mChannelsPerFrame) : -1
    }

    private func reapplyBleMaps(on engine: AVAudioEngine, reason: String) {
        let session = AVAudioSession.sharedInstance()
        let hwCh = max(Int(engine.inputNode.inputFormat(forBus: 0).channelCount),
                       session.maximumInputNumberOfChannels)
        // Validate the ENTIRE dualRoute layout before touching any channel map.
        guard let iau = engine.inputNode.audioUnit,
              let inMap = bleInputMap(hardwareChannels: hwCh) else {
            appendLog("BLE maps blocked (\(reason)): 4ch mic+HFP layout missing (hfpIn=\(session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }))")
            return
        }
        let inCh = auChannels(iau, scope: kAudioUnitScope_Input, bus: 1)
        guard inCh == inMap.count else {
            appendLog("BLE maps blocked (\(reason)): inMap=\(inMap.count) au=\(inCh)")
            return
        }
        guard let au = engine.outputNode.audioUnit else {
            appendLog("BLE maps blocked (\(reason)): no output audio unit")
            return
        }
        let outCh = auChannels(au, scope: kAudioUnitScope_Output, bus: 0)
        let playerCh = auChannels(au, scope: kAudioUnitScope_Input, bus: 0)
        guard outCh >= 4, playerCh >= 2 else {
            appendLog("BLE maps blocked (\(reason)): out=\(outCh) in=\(playerCh) (need 4ch dualRoute)")
            return
        }
        setBleInputMap(iau, inMap, reason: reason)
        let map = bleCrossbarMap(outCh)
        setBleOutputMap(au, map, reason: reason)
        engine.outputNode.auAudioUnit.channelMap = map.map { NSNumber(value: $0) }
        let auMap = engine.outputNode.auAudioUnit.channelMap?.map { $0.int32Value } ?? []
        appendLog("BLE auMap \(reason) set=\(map) read=\(auMap)")
    }

    private func reapplyBleMaps(_ reason: String) {
        guard let engine = bleEngine else { return }
        reapplyBleMaps(on: engine, reason: reason)
    }

    /// Stereo player buffer: source 0 = iPhone mic (to HFP via the map),
    /// source 1 = far end (to the speaker via the map).
    private func scheduleBleStereo(src: AVAudioPCMBuffer, player: AVAudioPlayerNode, format: AVAudioFormat) {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: src.frameLength),
              let s = src.floatChannelData, let d = out.floatChannelData else { return }
        out.frameLength = src.frameLength
        let n = Int(src.frameLength)
        // Only the 4-ch dualRoute crossbar has a separate HFP pair for the
        // uplink mic. In the 2-ch minimal engine (or after HFP drops out) the
        // player feeds the built-in speaker directly: output must be silent,
        // not the iPhone mic.
        let outputAllowed = bleOutputHasHFP && !bleMinimalEngine
        let hasFar = src.format.channelCount > 1 && bleFarAudioAllowed && outputAllowed
        for i in 0..<n {
            d[0][i] = outputAllowed ? s[0][i] : 0
            // Unity: loudness is controlled by the real system volume bar
            // (SystemVolume), not by a hidden digital gain. Far-end stays muted
            // until SCO is confirmed / clean far audio is detected: this blocks
            // HFP mic loopback from ever reaching the iPhone speaker.
            d[1][i] = hasFar ? s[1][i] : 0
        }
        player.scheduleBuffer(out)
    }

    private func noteBleHfpLevel(_ rms: Float) {
        guard bleActive, callState.isInCall, bleEngine != nil else { return }
        if rms > 0.000001 {
            bleHfpZeroSince = nil
            // Audio is actually flowing: any earlier recovery worked. Reset the
            // strike count so a later transient stall gets the full budget
            // instead of logging "still dead" while the call is healthy.
            if bleAudioRecoveries != 0 {
                bleAudioRecoveries = 0
                appendLog("BLE audio healthy again; recovery counter reset")
            }
        } else if bleHfpZeroSince == nil {
            bleHfpZeroSince = Date()
        }
    }

    /// Checks liveness independently of the tap: if the tap itself stopped
    /// (the 158 failure), no `tap rms` line is ever produced again, so a
    /// level-only watchdog can never fire. This timer catches a dead tap too.
    private func startBleWatchdog() {
        bleWatchdogTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.bleWatchdogTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        bleWatchdogTimer = timer
    }

    private func bleWatchdogTick() {
        let now = Date()
        if bleActive, callState.isInCall {
            if RelayLinkManager.shared.isReady {
                bleLinkDownSince = nil
                // A silent BLE drop during a call can leave isReady=true for
                // ~30 s. The Digit re-sends DIALING/ACTIVE every ~600 ms; if
                // that authoritative heartbeat stops *and* no other inbound
                // frame/pong arrives, recycle the LE link. Allow a wider grace
                // because a shared-link SMS page can delay one STATE frame.
                let inboundSilent = now.timeIntervalSince(RelayLinkManager.shared.lastInboundAt) > 12.0
                if !callState.isIncoming,
                   now.timeIntervalSince(bleLastStateAt) > 6.0,
                   inboundSilent,
                   now.timeIntervalSince(bleLastForceRecycleAt) > 8.0 {
                    bleLastForceRecycleAt = now
                    appendLog("BLE state heartbeat stale -> recycling control link")
                    RelayLinkManager.shared.forceRecycle(reason: "state-heartbeat-stale")
                }
            } else {
                if bleLinkDownSince == nil { bleLinkDownSince = now }
                let downFor = now.timeIntervalSince(bleLinkDownSince ?? now)
                let audioStale = bleAudioSeenAt == nil || now.timeIntervalSince(bleAudioSeenAt ?? now) > 6.0
                if !callState.isActive, downFor > 12.0, audioStale {
                    appendLog("BLE down for \(Int(downFor))s with no call audio -> clearing stale calling UI")
                    _ = RelayLinkManager.shared.hangup()
                    resetCall()
                    return
                }
            }
            let session = AVAudioSession.sharedInstance()
            let routeHFP = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
            bleOutputHasHFP = session.currentRoute.outputs.contains { $0.portType == .bluetoothHFP }
            if !bleOutputHasHFP { bleFarAudioAllowed = false }
            if routeHFP { bleHfpWasUpForCall = true }
            // The HFP SLC is now kept connected across call ends, so
            // availableInputs can keep listing BluetoothHFP after SCO closes.
            // Only treat this as "call ended" if the HFP/SCO route was actually
            // up during this call and then disappeared. A call that never got
            // HFP at all is handled by the BLE-down/no-audio watchdog above.
            if !RelayLinkManager.shared.isReady, bleHfpWasUpForCall, !routeHFP {
                if bleNoHfpHoldSince == nil { bleNoHfpHoldSince = now }
                let grace: TimeInterval = callState.isActive ? 3.0 : 1.5
                if let since = bleNoHfpHoldSince, now.timeIntervalSince(since) > grace {
                    appendLog("HFP/SCO closed while BLE down -> ending call UI")
                    _ = RelayLinkManager.shared.hangup()
                    resetCall()
                    return
                }
            } else {
                bleNoHfpHoldSince = nil
            }
        }
        guard bleActive, callState.isInCall, bleEngine != nil, !bleEngineStarting else { return }
        // A partial 2-channel route (e.g. stale/duplicate HFP connection) is
        // never safe for the crossbar. Tear down and rebuild instead of leaving
        // a layout where mic could reach the speaker.
        if !bleMinimalEngine, bleEngine != nil, !bleRouteLayoutReady() {
            if bleLayoutBadSince == nil {
                bleLayoutBadSince = now
                appendLog("BLE route layout is not 4ch mic+HFP -> waiting before playback")
            } else if let since = bleLayoutBadSince,
                      now.timeIntervalSince(since) > 1.5,
                      now.timeIntervalSince(bleLastLayoutRebuildAt) > 5.0 {
                bleLastLayoutRebuildAt = now
                bleLayoutBadSince = nil
                appendLog("BLE invalid route layout (not 4ch mic+HFP) -> rebuilding engine")
                restartBleAudio()
                return
            }
        } else {
            bleLayoutBadSince = nil
        }
        if bleScoConfirmed {
            // Authoritative SCO_ON from the Digit (best signal).
            if bleRouteLayoutReady() { activateBleScoAudio("sco-confirmed") }
        } else if let clean = bleCleanFarAudioAt, now.timeIntervalSince(clean) < 1.5,
                  bleRouteLayoutReady() {
            // Fallback when BLE is down and SCO_ON cannot be delivered: only
            // uncorrelated far-end energy plus a valid 4ch layout enables playback.
            if !bleFarAudioAllowed {
                appendLog("clean far-end audio detected -> enabling playback")
            }
            activateBleScoAudio("clean-far-audio")
        } else if let seen = bleAudioSeenAt, now.timeIntervalSince(seen) >= 1.5,
                  bleFarAudioAllowed, !bleScoConfirmed {
            bleFarAudioAllowed = false
            appendLog("far-end audio stale -> muting iPhone speaker output")
        }
        if bleMinimalEngine {
            // The fallback minimal engine is only meant to bridge the gap until
            // iOS exposes the BluetoothHFP port. If that port is available but
            // the active route is still Speaker, rebuild into the dualRoute
            // crossbar; otherwise log the available route (throttled) so a
            // stuck HFP/AVAudioSession state is visible in diagnostics.
            let session = AVAudioSession.sharedInstance()
            let routeHFP = session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
            let avail = (session.availableInputs ?? []).map { $0.portType.rawValue }.joined(separator: ",")
            let availHFP = (session.availableInputs ?? []).contains { $0.portType == .bluetoothHFP }
            let state = "route=\(routeHFP) avail=[\(avail)]"
            if state != bleLastHfpState {
                bleLastHfpState = state
                appendLog("BLE waiting for HFP route: \(state)")
            }
            if (routeHFP || availHFP), now.timeIntervalSince(bleLastHfpProbe) >= 1.0 {
                bleLastHfpProbe = now
                appendLog("BLE HFP port available but still minimal -> rebuilding for SCO")
                scheduleBleMinimalRebuild()
                return
            }
        }
        if let last = bleLastTapAt, now.timeIntervalSince(last) > 4.0 {
            recoverBleAudio("no input frames for \(Int(now.timeIntervalSince(last)))s")
            return
        }
    }

    private func recoverBleAudio(_ reason: String) {
        guard bleActive, callState.isInCall, !bleEngineStarting else { return }
        // Do NOT tear down the call UI just because the tap stalled; SCO setup
        // can be slow and the Digit owns when the call actually ends. After 4
        // failed recoveries rebuild the engine safely (off the main thread for
        // teardown) and keep the call UI.
        if bleAudioRecoveries >= 4 {
            if bleAudioRecoveries == 4 || bleAudioRecoveries % 10 == 0 {
                appendLog("BLE audio not restored after \(bleAudioRecoveries) recoveries; rebuilding audio engine safely")
                restartBleAudio()
            }
            return
        }
        // Retry with a cooldown instead of permanently giving up after three
        // strikes. A long call can hit several SCO transitions; the old cap
        // left it dead for the rest of the call even after audio returned.
        let now = Date()
        if let last = bleLastRecoveryAt, now.timeIntervalSince(last) < 1.0 { return }
        bleLastRecoveryAt = now
        bleAudioRecoveries += 1
        appendLog("BLE audio recovery \(bleAudioRecoveries): \(reason)")
        // NEVER remove/reinstall the tap or stop the engine here: on iOS 27
        // AVAudioNodeTap::Uninitialize deadlocks the main thread while HFP SCO
        // is live, which froze the whole app (and therefore CoreBluetooth) in
        // the middle of a call. Just re-request SCO and re-assert the maps.
        if !requestBleHfScoIfReady("recover") {
            appendLog("BLE audio recover: waiting for valid 4ch HFP layout before HFSCO")
        }
        reapplyBleMaps("recover")
    }

    private func stopBleEngine() {
        bleEngineStartGeneration &+= 1
        bleEngineStarting = false
        bleConfigRestartWork?.cancel()
        bleConfigRestartWork = nil
        bleMinimalRebuildWork?.cancel()
        bleMinimalRebuildWork = nil
        bleConfigRestartTries = 0
        if let observer = bleConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            bleConfigObserver = nil
        }
        if let observer = bleRouteObserver {
            NotificationCenter.default.removeObserver(observer)
            bleRouteObserver = nil
        }
        bleMinimalEngine = false
        bleWatchdogTimer?.invalidate()
        bleWatchdogTimer = nil
        bleReconnectTimer?.invalidate()
        bleReconnectTimer = nil
        let oldEngine = bleEngine
        let oldPlayer = blePlayer
        let hadTap = bleTapInstalled
        bleTapInstalled = false
        bleLastTapAt = nil
        bleHfpZeroSince = nil
        bleScoMapsApplied = false
        bleEngine = nil
        blePlayer = nil
        bleConverter = nil
        bleStereoFormat = nil
        if let oldEngine {
            bleTeardownQueue.async { [weak self] in
                // Keep both objects alive through tap removal, then park them
                // in bleRetiredAudio so their deallocation happens on the main
                // thread, never inside AVFAudio's RealtimeMessenger queue.
                withExtendedLifetime(oldPlayer) {
                    if hadTap { oldEngine.inputNode.removeTap(onBus: 0) }
                    oldEngine.stop()
                }
                DispatchQueue.main.async {
                    self?.retireBleAudio(oldEngine, oldPlayer)
                }
            }
        }
    }

    private func retireBleAudio(_ engine: AVAudioEngine, _ player: AVAudioPlayerNode?) {
        bleRetiredAudio.append((engine, player))
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, !self.bleRetiredAudio.isEmpty else { return }
            self.bleRetiredAudio.removeFirst()
        }
    }

    /// Re-open the engine on a fresh route after a recovery. The normal flow
    /// starts audio once on STATE ACTIVE, so this is only the safety net.
    /// Serialized so overlapping activation/recovery events cannot stop and
    /// start the audio unit concurrently (which crashed the mixer).
    private var bleRestarting = false
    private func restartBleAudio() {
        guard !bleRestarting else { return }
        bleRestarting = true
        // One clean rebuild: cancel any other pending minimal/config restart
        // so HFP appearing cannot trigger two stop/start cycles back-to-back.
        bleConfigRestartWork?.cancel()
        bleConfigRestartWork = nil
        bleMinimalRebuildWork?.cancel()
        bleMinimalRebuildWork = nil
        stopBleEngine()
        bleLastTapAt = Date()
        bleHfpZeroSince = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.bleRestarting = false
            guard self.bleActive else { return }
            self.configureBleAudio()
        }
    }

    private func placeBleCall(_ number: String) {
        let now = Date()
        // One user action = one relay call. A duplicate tap used to fire two
        // DIAL frames ~26 ms apart, and the second CallKit start failed with
        // "A call is already active" while starting a second audio engine.
        guard !callState.isInCall, !bleActive, !lanActive, !callKit.hasActiveCall else {
            appendLog("ignored duplicate Bluetooth dial \(number): call already in progress")
            return
        }
        guard now.timeIntervalSince(lastBleDialAt) >= 0.5 else {
            appendLog("ignored rapid duplicate Bluetooth dial \(number)")
            return
        }
        lastBleDialAt = now
        hangupGeneration &+= 1
        self.number = number
        callState = .outgoing(number)
        recents.insert(
            RecentCall(name: nil, number: number, date: Date(), incoming: false),
            at: 0
        )
        bleActive = true
        isSpeaker = false
        bleCallNumber = number
        callViewArmedAt = Date()
        usingCallKit = true
        bleAudioRecoveries = 0
        bleLastRecoveryAt = nil
        bleLastTapAt = nil
        bleHfpZeroSince = nil
        bleAudioSeenAt = nil
        bleCleanFarAudioAt = nil
        bleScoConfirmed = false
        bleFarAudioAllowed = false
        bleHfpWasUpForCall = false
        bleAnswerRequestedLocally = false
        bleLastStateAt = Date()
        bleLastForceRecycleAt = Date()
        bleLayoutBadSince = nil
        bleLinkDownSince = nil
        bleNoHfpHoldSince = nil
        bleScoMapsApplied = false
        bleVolumeSetForCall = false
        callKitAudioActive = false
        pendingCallKitConnected = false
        // Send DIAL before activating the audio session/CallKit. On this
        // iOS/Digit combination, audio activation can drop the BLE link; the
        // command has to be out before that happens or the Digit never dials.
        appendLog("dial \(number) over Bluetooth")
        let sent = RelayLinkManager.shared.dial(number)
        appendLog("DIAL sent=\(sent) ready=\(RelayLinkManager.shared.isReady)")
        guard sent else {
            appendLog("DIAL failed: Bluetooth link is not ready")
            lastError = "Bluetooth link is not connected. Try again."
            resetCall()
            return
        }
        // A DIAL that actually went out supersedes a queued HANGUP from the
        // previous call; if the dial failed above, keep it queued.
        RelayLinkManager.shared.cancelPendingHangup()
        // Do NOT send HFSCO here: wait until CallKit/AVAudioEngine has finished
        // starting on the final 4ch route (see finishBleEngineStart).
        // Show the iPhone call UI immediately. Audio setup (which can block for
        // several seconds) is deferred until CallKit activates the audio session,
        // so the Digit cannot connect before the iPhone UI/audio is ready.
        callKit.startOutgoingCall(number: number) { [weak self] uuid in
            guard let self, uuid == nil else { return }
            self.usingCallKit = false
            self.appendLog("CallKit start failed; starting BLE audio in-app")
            self.configureBleAudio()
        }
        appendLog("audio starts after CallKit activation")
        // Do not fake a connected call. The Digit sends STATE DIALING/ACTIVE;
        // if the BLE link is lost, the reconnect path keeps the UI and retries.
    }

    private func handleBleIncoming(_ number: String) {
        guard relayAuthorized else {
            appendLog("incoming Bluetooth call ignored: relay not enabled")
            _ = RelayLinkManager.shared.hangup()
            return
        }
        guard callState == .idle else {
            appendLog("ignoring second incoming Bluetooth call")
            _ = RelayLinkManager.shared.hangup()
            return
        }
        bleActive = true
        isSpeaker = false
        bleCallNumber = number
        callState = .incoming(number)
        pendingIncomingNumber = number
        lanRingStartedAt = Date()
        usingCallKit = true
        bleAudioRecoveries = 0
        bleLastRecoveryAt = nil
        bleLastTapAt = nil
        bleHfpZeroSince = nil
        bleAudioSeenAt = nil
        bleCleanFarAudioAt = nil
        bleScoConfirmed = false
        bleFarAudioAllowed = false
        bleHfpWasUpForCall = false
        bleAnswerRequestedLocally = false
        bleLastStateAt = Date()
        bleLastForceRecycleAt = Date()
        bleLayoutBadSince = nil
        bleLinkDownSince = nil
        bleNoHfpHoldSince = nil
        bleScoMapsApplied = false
        bleVolumeSetForCall = false
        callKitAudioActive = false
        pendingCallKitConnected = false
        // Do NOT start the audio engine at ring time. When the app is woken
        // from a long background sleep by a BLE ring, opening the multiRoute
        // audio session here can crash the audio stack. The engine is created
        // on answer (CallKit didActivate -> restartBleAudio), before the call
        // goes ACTIVE, so SCO still comes up.
        appendLog("incoming: audio deferred until answer")
        recents.insert(
            RecentCall(name: nil, number: number, date: Date(), incoming: true),
            at: 0
        )
        appendLog("incoming Bluetooth call from \(number)")
        callKit.reportIncomingCall(number: number) { [weak self] uuid in
            guard let self else { return }
            if uuid == nil {
                self.usingCallKit = false
                self.appendLog("CallKit refused the Bluetooth call; ringing in-app instead")
                self.notifyIncoming(number)
            }
        }
        if callUI != .system { notifyIncoming(number) }
    }

    /// Report the outgoing call as connected only after CallKit has actually
    /// activated the audio session. Reporting it early (when BLE STATE ACTIVE
    /// arrives before didActivate) makes the dualRoute channel layout/route
    /// stay in the pre-activation order: mic loops to the iPhone speaker and
    /// far-end goes back into HFP instead of the earpiece.
    private func reportCallKitConnectedIfPossible() {
        guard usingCallKit, callState.isInCall else { return }
        if callKitAudioActive {
            pendingCallKitConnected = false
            callKit.reportConnected()
        } else {
            pendingCallKitConnected = true
        }
    }

    private func handleBleState(_ state: String) {
        guard bleActive else { return }
        bleLastStateAt = Date()
        let number = bleCallNumber ?? callState.number ?? "Unknown"
        switch state {
        case "ACTIVE":
            let wasIncoming = callState.isIncoming
            let answeredElsewhere = wasIncoming && !bleAnswerRequestedLocally
            if answeredElsewhere {
                // Digit answered the incoming call locally. CallKit has no
                // public API to answer an incoming call on the iPhone, so the
                // ringing CallKit call can only be dismissed as answered
                // elsewhere. Continue the active call in the in-app UI/audio.
                appendLog("BLE active while incoming was not answered on iPhone -> answered elsewhere; stopping iPhone ring")
                if usingCallKit || callKit.hasActiveCall {
                    callKit.reportEnded(reason: .answeredElsewhere)
                }
                usingCallKit = false
                callKitAudioActive = false
                pendingCallKitConnected = false
            }
            let wasActive = callState.isActive
            markActive(number)
            // Per-call volume: on the first ACTIVE, move the *system* volume
            // bar once to the saved level for this mode. Periodic re-asserts
            // must not override a volume the user changed mid-call.
            if !wasActive {
                let v = Float(isSpeaker ? speakerVolume : earpieceVolume)
                appendLog("BLE volume: target \(Int((Double(v) * 100).rounded()))% (\(isSpeaker ? "speaker" : "earpiece"))")
            }
            if !answeredElsewhere {
                reportCallKitConnectedIfPossible()
            }
            if usingCallKit && !callKitAudioActive {
                // STATE ACTIVE can arrive from the Digit before CallKit has
                // activated the audio session. Requesting SCO / applying maps
                // now locks in the pre-activation dualRoute channel order
                // (mic loops to the iPhone speaker). Wait for didActivate.
                // The in-app path (usingCallKit=false) owns its own audio
                // session activation and does not wait for CallKit.
                appendLog("BLE active before CallKit audio activation; deferring SCO/maps")
                break
            }
            if wasActive && !answeredElsewhere {
                // Periodic STATE ACTIVE re-assert (self-heal after a dropped
                // notify). Do not re-run the heavy map/tap/engine work on every
                // re-send; reinstalling the tap every 5 s glitches the audio.
                break
            }
            if bleEngine != nil {
                // Keep the engine that has been running since dialling: the
                // old stop/start here opened a second SCO which the Digit's
                // one-shot HAL route never saw, leaving the far end on the
                // Digit's earpiece. Re-assert the maps across the transition.
                // Do NOT remove/reinstall the tap here: on iOS 27 that deadlocks
                // inside AVAudioNodeTap::Uninitialize while SCO/route is
                // changing and freezes the app's main thread (crash report
                // 2026-12-17 13:34). The tap was already rebuilt with the HFP
                // format when CallKit activated the audio session.
                reapplyBleMaps("active")
                if requestBleHfScoIfReady("active") {
                    appendLog("BLE active: keeping audio engine, requested SCO")
                } else {
                    appendLog("BLE active: engine ready but waiting for valid 4ch HFP layout before HFSCO")
                }
            } else if bleRestarting || bleEngineStarting {
                appendLog("BLE active while audio engine start pending; SCO will follow")
            } else {
                configureBleAudio()
            }
        case "DIALING":
            if !callState.isInCall { callState = .outgoing(number) }
        case "HELD":
            appendLog("Bluetooth call held")
        case "SCO_ON":
            bleScoConfirmed = true
            bleScoMapsApplied = false
            appendLog("Digit reports SCO UP")
            activateBleScoAudio("sco-on")
        case "SCO_OFF":
            bleScoConfirmed = false
            bleFarAudioAllowed = false
            bleScoMapsApplied = false
            appendLog("Digit reports SCO DOWN")
        case "ENDED":
            appendLog("Bluetooth call ended by the SIM phone")
            resetCall()
        default:
            break
        }
    }

    /// Mark the call active and start its timer (idempotent).
    private func markActive(_ number: String) {
        if !callState.isActive { callStartedAt = Date() }
        callState = .active(number)
    }

    // MARK: - Wi-Fi SIM phone calls

    private func placeLanCall(_ number: String, subId: Int) {
        // A call that is still up on the SIM phone must be cleared first: the
        // Digit's end can silently fail, and dialling again would otherwise
        // just join the call that is already up.
        if lan.inCall {
            appendLog("SIM phone still in a call; ending it before dialling")
            hangupGeneration &+= 1
            lan.hangup()
            let generation = hangupGeneration
            waitForIdle(tries: 8, generation: generation) { [weak self] in
                self?.beginLanCall(number, subId: subId)
            }
            return
        }
        beginLanCall(number, subId: subId)
    }

    private func beginLanCall(_ number: String, subId: Int) {
        hangupGeneration &+= 1
        self.number = number
        callState = .outgoing(number)
        recents.insert(
            RecentCall(name: nil, number: number, date: Date(), incoming: false),
            at: 0
        )
        lanActive = true
        // Calls the user starts are shown in our own call screen: CallKit's
        // screen cannot be styled and its controls bypass the relay's audio.
        usingCallKit = false
        lan.systemOwnsAudioRoute = false
        lanCallId = "lan-\(Int(Date().timeIntervalSince1970 * 1000))"
        callViewArmedAt = Date()
        lanCallFinished = false
        lanMissedPolls = 0
        lan.call(number, subId: subId)
        lan.startAudio()
        lan.refreshState()
        startLanPolling()
        appendLog("dial \(number) over Wi-Fi (sub \(subId))")
    }

    /// Woken by an APNs VoIP push. iOS requires CallKit to be told about a call
    /// immediately, even before the relay link is up.
    private func handleVoipPush(_ number: String) {
        appendLog("VoIP push: incoming \(number.isEmpty ? "unknown" : number)")
        guard callState == .idle else {
            _ = callKit.reportIncomingCall(number: number) { _ in }
            return
        }
        lanActive = true
        lanCallFinished = false
        lanMissedPolls = 0
        lanAnswerGraceUntil = nil
        lanRingStartedAt = Date()
        lanPushRingUntil = Date().addingTimeInterval(8)
        lanCallId = "lan-push-\(Int(Date().timeIntervalSince1970 * 1000))"
        pendingIncomingNumber = number
        self.number = number
        callState = .incoming(number)
        recents.insert(
            RecentCall(name: nil, number: number, date: Date(), incoming: true),
            at: 0
        )
        usingCallKit = true
        lan.systemOwnsAudioRoute = true
        connectLanForPush()
        startLanPolling()
        callKit.reportIncomingCall(number: number) { [weak self] uuid in
            if uuid == nil {
                self?.usingCallKit = false
                self?.lan.systemOwnsAudioRoute = false
                self?.notifyIncoming(number)
            }
        }
    }

    /// Brings the link up for a push without waiting for a fresh account check:
    /// the cached grant and the stored host are enough to answer the ring.
    private func connectLanForPush() {
        guard let host = UserDefaults.standard.string(forKey: "lanSimHost"),
              !host.isEmpty, !lan.connected else { return }
        lan.connect(host: host)
    }

    /// A ringing call on the SIM phone, pushed by the daemon's RING line.
    private func handleLanIncoming(_ number: String) {
        guard RelayAccess.shared.isAllowed else {
            appendLog("incoming call ignored: relay not enabled")
            return
        }
        guard callState == .idle else {
            appendLog("ignoring second incoming call")
            return
        }
        lanActive = true
        lanCallFinished = false
        lanMissedPolls = 0
        lanAnswerGraceUntil = nil
        lanRingStartedAt = Date()
        lanCallId = "lan-in-\(Int(Date().timeIntervalSince1970 * 1000))"
        pendingIncomingNumber = number
        self.number = number
        callState = .incoming(number)
        recents.insert(
            RecentCall(name: nil, number: number, date: Date(), incoming: true),
            at: 0
        )
        appendLog("incoming Wi-Fi call from \(number.isEmpty ? "unknown" : number)")
        startLanPolling()
        usingCallKit = false
        if callUI == .system {
            // Assume CallKit owns the ring screen before asking, so our own
            // call screen does not flash behind it.
            usingCallKit = true
            lan.systemOwnsAudioRoute = true
            callKit.reportIncomingCall(number: number) { [weak self] uuid in
                if uuid == nil {
                    self?.appendLog("CallKit refused the incoming call; ringing in-app instead")
                    self?.usingCallKit = false
                    self?.lan.systemOwnsAudioRoute = false
                    self?.callUI = .inApp
                    self?.notifyIncoming(number)
                }
            }
        } else {
            notifyIncoming(number)
        }
    }

    /// Banner + sound for an incoming call while the app is in the foreground.
    private func notifyIncoming(_ number: String) {
        let content = UNMutableNotificationContent()
        content.title = "Incoming call"
        content.body = number.isEmpty ? "Wi-Fi SIM phone" : number
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: "incoming-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
        )
    }

    private func startLanPolling() {
        lanPollTimer?.invalidate()
        lanPollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.lanActive else { return }
            self.lan.refreshState()
            self.syncLanCallState()
        }
    }

    /// Mirrors the daemon's call state into the app's call UI.
    private func syncLanCallState() {
        guard lanActive else { return }
        // A push just started the ring; let the relay link come up before a
        // "not in call" poll is allowed to dismiss it.
        if case .incoming = callState, let until = lanPushRingUntil {
            // Only wait while the link is still coming up. Once connected, the
            // daemon's own state decides immediately, so a missed call does not
            // keep ringing on the iPhone.
            if !lan.connected, Date() < until {
                lanMissedPolls = 0
                return
            }
            lanPushRingUntil = nil
        }
        // While the SIM phone is still ringing, neither "not in call" nor a
        // stale conn flag may end the incoming screen.
        if lan.ringing, case .incoming = callState {
            lanMissedPolls = 0
            return
        }
        if lan.answered {
            lanMissedPolls = 0
            lanAnswerGraceUntil = nil
            if let id = lanCallId {
                lanCallId = nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // The database decides per call; a refusal ends the relay
                    // instead of leaving an unauthorized call up.
                    let ok = await RelayAccess.shared.consume(callId: id)
                    self.appendLog("consume -> \(ok) "
                        + "reason=\(RelayAccess.shared.lastCallReason ?? "-")")
                    guard !ok else { return }
                    let reason = RelayAccess.shared.lastCallReason ?? "unknown"
                    self.lastError = "Relay isn't enabled for this account (\(reason))."
                    // A refusal also clears the snapshot, which drops the link;
                    // only hang up here if the call is still up.
                    guard self.lanActive else { return }
                    self.appendLog("relay call refused: \(reason)")
                    self.hangupLan("relay-refused")
                }
            }
            if case .active = callState { return }
            markActive(number)
            callKit.reportConnected()
            appendLog("LAN call active")
            uploadDiagnostics(event: "call-active")
        } else if !lan.inCall, !lanCallFinished {
            // Two consecutive quiet polls before closing the UI: a single
            // transient "not in call" used to dismiss and re-open the screen.
            guard case .incoming = callState else {
                if case .outgoing = callState {
                    // A rejected or lost dial would otherwise leave "Callingâ€¦"
                    // on screen forever. The SIM phone's call-state poll can
                    // take a while to appear, so allow 30 s.
                    guard let armed = callViewArmedAt,
                          Date().timeIntervalSince(armed) > 30 else { return }
                    lanMissedPolls += 1
                    guard lanMissedPolls >= 3 else { return }
                    lanCallFinished = true
                    appendLog("call did not start on the SIM phone")
                    callKit.reportEnded()
                    resetCall()
                    return
                }
                guard case .active = callState else { return }
                // Just answered: the daemon has not reported conn=1 yet.
                if let grace = lanAnswerGraceUntil, Date() < grace { return }
                lanAnswerGraceUntil = nil
                lanMissedPolls += 1
                guard lanMissedPolls >= 2 else { return }
                lanCallFinished = true
                appendLog("LAN call ended by the SIM phone")
                callKit.reportEnded()
                resetCall()
                return
            }
            // Still ringing on the SIM phone: "not in a call" is expected.
            guard !lan.ringing else {
                lanMissedPolls = 0
                return
            }
            lanMissedPolls += 1
            guard lanMissedPolls >= 2 else { return }
            lanCallFinished = true
            appendLog("incoming call ended before answer")
            callKit.reportEnded()
            resetCall()
        }
    }

    /// Shows a call that is already up on the SIM phone even though this app is
    /// not showing it. Without this the call is invisible here and the only way
    /// to end it is the SIM phone itself.
    private func adoptSimCall() {
        let now = Date()
        // Only adopt a call that this app is not already showing. Without these
        // guards every STATE poll re-adopted the call we just placed, which
        // renamed it to "Unknown" and made the call screen flicker.
        guard !lanActive, case .idle = callState else { return }
        guard now > lanIgnoreAdoptUntil else { return }
        guard now.timeIntervalSince(adoptedCallAt) > 3 else { return }
        adoptedCallAt = now
        lanActive = true
        lanCallFinished = false
        lanMissedPolls = 0
        lanAnswerGraceUntil = now.addingTimeInterval(10)
        lanCallId = nil
        number = "Unknown"
        callStartedAt = now
        callState = .active("Unknown")
        callViewArmedAt = now
        startLanPolling()
        lan.startAudio()
        lan.refreshState()
        appendLog("adopted a call already active on the SIM phone")
    }

    private func hangupLan(_ source: String = "ui") {
        appendLog("hangupLan(\(source))")
        lanIgnoreAdoptUntil = Date().addingTimeInterval(6)
        // The dial tap can land on the End button as the call screen appears.
        if case .outgoing = callState, let armed = callViewArmedAt,
           Date().timeIntervalSince(armed) < 1.5 {
            appendLog("ignored early end (outgoing)")
            return
        }
        if case .incoming = callState {
            // Logged by decline() with its source; CallKit end logs above.
            lan.reject()
        } else {
            appendLog("end \(callState.number ?? "-") (Wi-Fi)")
            lan.hangup()
        }
        hangupGeneration &+= 1
        confirmHangup(attempt: 1, generation: hangupGeneration)
        lan.stopAudio()
        if callKit.hasActiveCall { callKit.endActiveCall() }
        resetCall()
    }

    /// The SIM phone's end goes through the Digit's Gaia bridge, which can drop
    /// a command or lag behind. A call that is still up makes the next dial
    /// look like it "connected instantly" to the old call, so confirm the end
    /// and repeat it until the daemon reports idle.
    private func confirmHangup(attempt: Int, generation: Int) {
        guard attempt <= 3, generation == hangupGeneration else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, generation == self.hangupGeneration else { return }
            self.lan.refreshState()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self, generation == self.hangupGeneration else { return }
                guard self.lan.inCall else {
                    if attempt > 1 { self.appendLog("hangup confirmed after \(attempt) tries") }
                    return
                }
                self.appendLog("hangup not confirmed; retry \(attempt)")
                self.lan.hangup()
                if attempt == 3 {
                    self.lastError = "The SIM phone did not end the call. End it on the phone."
                }
                self.confirmHangup(attempt: attempt + 1, generation: generation)
            }
        }
    }

    /// Poll the daemon until it reports no call, then run the dial. Used when
    /// the SIM phone still holds a call from a failed end.
    private func waitForIdle(tries: Int, generation: Int, then run: @escaping () -> Void) {
        guard generation == hangupGeneration else { return }
        guard tries > 0 else {
            appendLog("SIM phone still in a call; dialling anyway")
            run()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, generation == self.hangupGeneration else { return }
            self.lan.refreshState()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, generation == self.hangupGeneration else { return }
                if self.lan.inCall {
                    self.waitForIdle(tries: tries - 1, generation: generation, then: run)
                } else {
                    run()
                }
            }
        }
    }

    func call(_ number: String) {
        self.number = number
        placeCall(number)
    }

    func accept() {
        guard case .incoming(let number) = callState else { return }
        pendingIncomingNumber = number

        if lanActive {
            appendLog("answer \(number): Wi-Fi SIM phone")
            lanMissedPolls = 0
            lanAnswerGraceUntil = Date().addingTimeInterval(10)
            lan.answer()
            lan.startAudio()
            markActive(number)
            lan.refreshState()
            if callUI == .system { callKit.answerActiveCall() }
            return
        }

        if bleActive {
            appendLog("answer \(number): Bluetooth")
            bleAnswerRequestedLocally = true
            if callKit.hasActiveCall {
                callKit.answerActiveCall()
            } else {
                usingCallKit = false
                _ = RelayLinkManager.shared.answer()
                markActive(number)
                configureBleAudio()
            }
            return
        }

        // Nothing to answer: the only relay path is the Wi-Fi SIM phone.
        appendLog("answer \(number): no active link")
        resetCall()
    }

    func decline(from source: String = "ui") {
        // The notification tap that opens the app can land on the incoming
        // screen; never let the first second end the call.
        if case .incoming = callState, let started = lanRingStartedAt,
           Date().timeIntervalSince(started) < 1.0 {
            appendLog("ignored early decline (\(source))")
            return
        }
        if bleActive {
            appendLog("decline \(source) \(callState.number ?? "-") (Bluetooth)")
            _ = RelayLinkManager.shared.hangup()
            resetCall()
            return
        }
        if lanActive {
            appendLog("decline \(source) \(callState.number ?? "-") (Wi-Fi)")
            hangupLan("decline")
            return
        }
        appendLog("decline \(source) \(callState.number ?? "-")")
        pendingIncomingNumber = nil
        if callKit.hasActiveCall { callKit.endActiveCall() }
        resetCall()
    }

    func end() {
        if lanActive { hangupLan("end"); return }
        if bleActive {
            appendLog("end \(callState.number ?? "-") (Bluetooth)")
            _ = RelayLinkManager.shared.hangup()
            resetCall()
            return
        }
        appendLog("end \(callState.number ?? "-")")
        pendingIncomingNumber = nil
        if callKit.hasActiveCall { callKit.endActiveCall() }
        resetCall()
    }

    private func resetCall() {
        callState = .idle
        number = ""
        pendingIncomingNumber = nil
        callStartedAt = nil
        lanPollTimer?.invalidate()
        lanPollTimer = nil
        bleReconnectTimer?.invalidate()
        bleReconnectTimer = nil
        lanAnswerGraceUntil = nil
        lanRingStartedAt = nil
        lanPushRingUntil = nil
        callViewArmedAt = nil
        // The relay call is over: clear the system call and its audio session
        // even if the call never reached "active" here. Otherwise CallKit keeps
        // the microphone (orange dot) and blocks the app behind a dead call UI.
        callKit.reportEnded()
        usingCallKit = false
        lan.systemOwnsAudioRoute = false
        lanActive = false
        lan.stopAudio()
        callKitAudioActive = false
        pendingCallKitConnected = false
        bleActive = false
        bleCallNumber = nil
        bleAudioRecoveries = 0
        bleLastRecoveryAt = nil
        bleLastTapAt = nil
        bleHfpZeroSince = nil
        bleAudioSeenAt = nil
        bleCleanFarAudioAt = nil
        bleScoConfirmed = false
        bleFarAudioAllowed = false
        bleHfpWasUpForCall = false
        bleAnswerRequestedLocally = false
        bleLastStateAt = Date()
        bleLayoutBadSince = nil
        bleLastLayoutRebuildAt = Date.distantPast
        bleLinkDownSince = nil
        bleNoHfpHoldSince = nil
        stopBleEngine()
        if RelayLinkMode.current == .bluetooth {
            // Reconnect aggressively as soon as the call is over (and again when
            // CallKit finishes deactivating the audio/SCO session).
            RelayLinkManager.shared.callEndedAndAudioStopped()
        }
        // Do not let the next STATE poll re-adopt the call that just closed.
        lanIgnoreAdoptUntil = Date().addingTimeInterval(6)
        lan.resetCallState()
        uploadDiagnostics(event: "call-end", force: true)
    }

    func toggleMute() {
        isMuted.toggle()
        if lanActive {
            lan.setMicMuted(isMuted)
        }
        callKit.setMuted(isMuted)
    }

    func toggleSpeaker() {
        isSpeaker.toggle()
        if lanActive {
            lan.setSpeaker(isSpeaker)
            return
        }
        if bleActive {
            appendLog("BLE in-call audio button -> \(isSpeaker ? "speaker" : "earpiece ch \(earpieceChannel)")")
            // The crossbar map is applied to the live output unit; no engine
            // restart (and no SCO transition) is needed.
            reapplyBleMaps("toggle")
            // The SCO is already up here, so setting the bar is safe. Apply the
            // saved level for the new mode once.
            let v = Float(isSpeaker ? speakerVolume : earpieceVolume)
            bleVolumeSetForCall = true
            SystemVolume.shared.set(v)
            appendLog("BLE audio mode volume -> \(Int((Double(v) * 100).rounded()))%")
        }
    }

    /// DTMF is not carried by the Wi-Fi relay protocol, so the in-call keypad
    /// stays silent rather than pretending a tone was sent.
    func sendDTMF(_ digit: Character) {
        if bleActive {
            _ = RelayLinkManager.shared.dtmf(digit)
            appendLog("DTMF \(digit) over Bluetooth")
            return
        }
        appendLog("DTMF \(digit) ignored: not supported on Wi-Fi calls")
    }

    /// Forget the Wi-Fi SIM phone.
    func forgetLanSimPhone() {
        UserDefaults.standard.removeObject(forKey: "lanSimHost")
        selectedLanSubId = nil
        lan.disconnect()
        appendLog("Wi-Fi SIM phone forgotten")
    }

    @Published private(set) var blockedNumbers: Set<String> = []
    private var deletedContacts: Set<String> = []

    // MARK: - Contacts

    /// Loads the device's contacts so Favourites, Contacts and the keypad's
    /// suggestion all use the real address book.
    func loadContacts() {
        let store = CNContactStore()
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited:
            fetchContacts(store)
        case .notDetermined:
            store.requestAccess(for: .contacts) { [weak self] granted, _ in
                guard granted else { return }
                self?.fetchContacts(store)
            }
        default:
            break
        }
    }

    private func fetchContacts(_ store: CNContactStore) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let keys: [CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactPhoneNumbersKey as CNKeyDescriptor,
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            var found: [RelayContact] = []
            let deleted = self?.deletedContacts ?? []
            try? store.enumerateContacts(with: request) { contact, _ in
                let name = CNContactFormatter.string(from: contact, style: .fullName)
                    ?? contact.organizationName
                guard !name.isEmpty else { return }
                for phone in contact.phoneNumbers {
                    let value = phone.value.stringValue
                    guard value.filter(\.isNumber).count >= 3 else { continue }
                    let candidate = RelayContact(name: name, number: value, contactIdentifier: contact.identifier)
                    if deleted.contains(Self.contactKey(candidate)) { continue }
                    found.append(candidate)
                }
            }
            var seen = Set<String>()
            let unique = found
                .filter { seen.insert("\($0.name)|\($0.number)").inserted }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async { self?.contacts = unique }
        }
    }

    func clearLog() {
        logLines.removeAll()
    }

    // MARK: - Diagnostics

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    /// Everything needed to diagnose a failed install without a debugger: build,
    /// OS, link state, audio route, and the last structured CallKit error.
    func diagnosticsHeader() -> String {
        var lines = [
            "PhoneRelay diagnostics",
            "generated: \(ISO8601DateFormatter().string(from: Date()))",
            "app: \(Self.appVersion) (\(Self.appBuild))",
            "bundle: \(Bundle.main.bundleIdentifier ?? "-")",
            "ios: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "device: \(UIDevice.current.model) \(UIDevice.current.identifierForVendor?.uuidString ?? "-")",
            "call UI: \(callUI.title)",
            "call: \(String(describing: callState)) callKitActive=\(callKit.hasActiveCall)",
            "upload endpoint: \(uploadEndpoint)",
            "upload ntfy: \(lastUploadNtfy ?? "never")",
            "upload local: \(lastUploadLocal ?? "never")",
        ]
        if let callKitDiagnostic {
            lines.append("last CallKit error: \(callKitDiagnostic)")
        } else {
            lines.append("last CallKit error: none")
        }
        if let lastError {
            lines.append("last error: \(lastError)")
        }
        lines.append("callKit state: \(callKit.diagnosticsSummary)")
        return lines.joined(separator: "\n")
    }

    func logText() -> String {
        var lines = [diagnosticsHeader(), "", "--- connection log ---"]
        lines.append(contentsOf: logLines.isEmpty ? ["(empty)"] : logLines)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes the diagnostics bundle to a temp `.txt` so it can be shared with
    /// the system share sheet (AirDrop, Mail, Messages, Notesâ€¦).
    func logFileURL() -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhoneRelay-log.txt")
        do {
            try logText().write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            appendLog("could not write log file: \(error.localizedDescription)")
            return nil
        }
    }

    /// Reports a throwaway CallKit call so the exact system error shows up in
    /// Diagnostics even when no real call is in progress.
    func testCallKitReport() {
        guard callState == .idle else {
            lastError = "End the current call before running the CallKit test."
            return
        }
        callKitDiagnostic = nil
        let number = "+92 300 1234567"
        appendLog("CallKit test: reporting fake incoming \(number) (call UI=\(callUI.title))")
        _ = callKit.reportIncomingCall(number: number) { [weak self] uuid in
            guard let self else { return }
            guard uuid != nil else {
                self.appendLog("CallKit test: report failed, see diagnostics")
                return
            }
            self.appendLog("CallKit test: report accepted, ending in 3s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.callKit.reportEnded(reason: .remoteEnded)
                self?.appendLog("CallKit test: ended")
            }
        }
    }

    // MARK: - Automatic diagnostics

    func appBecameActive() {
        // Attach the hidden volume view while idle, never during a call: adding
        // it mid-call disturbs the audio route and blocks the HFP SCO.
        SystemVolume.shared.attach()
        WatchdogNotification.shared.refresh(force: true)
        if RelayLinkMode.current == .bluetooth {
            RelayLinkManager.shared.appActivated()
            // Restore the HFP "keep SLC up" hint after a background period
            // (appDidEnterBackground sent HFKEEP 0). The ready handler sends it
            // again on a fresh link; this covers an already-ready link.
            _ = RelayLinkManager.shared.setKeptAlive(true)
        }
        // Bluetooth is not part of the product: the relay runs over Wi-Fi.
        Task { @MainActor in
            if RelayAccess.shared.token != nil {
                // A device token from an activation code is a complete relay
                // credential; Apple sign-in is optional.
                await RelayAccess.shared.heartbeat()
            } else if GoogleAuth.shared.isSignedIn {
                _ = await RelayAccess.shared.login()
            } else {
                RelayAccess.shared.forget()
            }
            // Offline still uses the cached grant: the network must not block a
            // relay that the database allowed earlier.
            relayAccessChecked()
        }
        loadContacts()
        uploadDiagnostics(event: "foreground")
    }

    func appDidEnterBackground() {
        // Keep HFKEEP 1: the HFP SLC must stay up so iOS always exposes the
        // BluetoothHFP route when a call starts. The Digit now backs off HFP
        // reconnect retries and skips them when the BLE app link is gone, so
        // keeping this flag set can no longer cause the overnight page storm.
        // Give the force-quit watchdog a full interval starting now.
        WatchdogNotification.shared.refresh(force: true)
        uploadDiagnostics(event: "background", force: true)
    }

    func uploadNow() {
        uploadDiagnostics(event: "manual", force: true)
    }

    func uploadDiagnostics(event: String, force: Bool = false) {
        let now = Date()
        if !force, now.timeIntervalSince(lastUploadAt) < 20 { return }
        // Even a forced upload should not repeat the same event in a burst
        // (call-active/call-end can fire twice from the UI and the call poll).
        if event == lastEvent, now.timeIntervalSince(lastEventAt) < 10 { return }
        lastUploadAt = now
        lastEvent = event
        lastEventAt = now

        // Store diagnostics locally; never upload to a public relay. The user
        // shares the log from Settings when reporting a problem.
        appendLog("diagnostics captured (\(event))")
    }

    private func makePayload(event: String) -> DiagnosticsPayload {
        DiagnosticsPayload(
            schema: 1,
            event: event,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            app: Self.appVersion,
            build: Self.appBuild,
            bundle: Bundle.main.bundleIdentifier ?? "-",
            ios: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            device: UIDevice.current.model,
            vendorId: UIDevice.current.identifierForVendor?.uuidString ?? "-",
            callUI: callUI.title,
            bleState: "n/a",
            attested: false,
            connectedName: nil,
            callState: String(describing: callState),
            audioRoute: "Wi-Fi",
            audioError: nil,
            hfpPaired: false,
            routeReport: "",
            lastError: lastError,
            callKit: callKitDiagnostic,
            probes: [],
            logLines: Array(logLines.suffix(Self.logLineLimit(for: event)))
        )
    }

    private static func logLineLimit(for event: String) -> Int {
        switch event {
        case "manual", "call-end": return 250
        case "audio-probe": return 80
        default: return 120
        }
    }

    private static func clock() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }


    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "\(formatter.string(from: Date())) \(message)"
        if Thread.isMainThread {
            logLines.append(line)
            if logLines.count > 250 { logLines.removeFirst(logLines.count - 250) }
            persist(line)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.appendLog(message)
            }
        }
        print("[PhoneRelay] \(line)")
        relayLogger.notice("\(line, privacy: .public)")
    }

    /// Persisted log line from the UI layer (also goes to the unified log).
    func note(_ message: String) {
        appendLog(message)
    }

    private func persist(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if logHandle == nil {
            if !FileManager.default.fileExists(atPath: logFileURLOnDisk.path) {
                FileManager.default.createFile(atPath: logFileURLOnDisk.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: logFileURLOnDisk) else { return }
            handle.seekToEndOfFile()
            logHandle = handle
        }
        try? logHandle?.write(contentsOf: data)
    }

    private func restoreLogFromDisk() {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURLOnDisk.path),
           let size = attrs[.size] as? Int,
           size > 1_000_000 {
            try? FileManager.default.removeItem(at: logFileURLOnDisk)
        }
        guard let text = try? String(contentsOf: logFileURLOnDisk, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(200)
        guard !lines.isEmpty else { return }
        logLines.append("--- restored \(lines.count) lines from a previous session ---")
        logLines.append(contentsOf: lines.map(String.init))
    }

    func simulateIncoming() {
        #if DEBUG
        guard callState == .idle else { return }
        let number = "+92 300 1234567"
        callState = .incoming(number)
        guard callUI == .system else { return }
        callKit.reportIncomingCall(number: number) { _ in }
        #endif
    }
}

// MARK: - CallKit delegate

extension PhoneModel: CallKitManagerDelegate {
    func callKitDidRequestStart(number: String, callUUID: UUID) {
        appendLog("CallKit start \(number)")
        // A Wi-Fi call is placed by the app itself; CallKit only mirrors it.
        if lanActive || bleActive { return }
        appendLog("CallKit start ignored: no SIM phone call in progress")
    }

    func callKitDidRequestAnswer(callUUID: UUID) {
        appendLog("CallKit answer")
        if bleActive, case .incoming(let number) = callState {
            bleAnswerRequestedLocally = true
            bleCallNumber = number
            _ = RelayLinkManager.shared.answer()
            markActive(number)
            return
        }
        guard lanActive, case .incoming(let number) = callState else {
            appendLog("CallKit answer ignored: no call ringing")
            return
        }
        lan.answer()
        lan.startAudio()
        markActive(number)
        lan.refreshState()
    }

    func callKitDidRequestEnd(callUUID: UUID) {
        appendLog("CallKit end")
        if bleActive {
            _ = RelayLinkManager.shared.hangup()
            resetCall()
            return
        }
        if lanActive {
            hangupLan("callkit-end")
            return
        }
        resetCall()
    }

    func callKitDidRequestMute(_ muted: Bool, callUUID: UUID) {
        isMuted = muted
        if lanActive {
            lan.setMicMuted(muted)
        }
    }

    func callKitDidRequestDTMF(_ digit: Character, callUUID: UUID) {
        if bleActive {
            _ = RelayLinkManager.shared.dtmf(digit)
            appendLog("DTMF \(digit) over Bluetooth")
            return
        }
        appendLog("DTMF \(digit) ignored: not supported on Wi-Fi calls")
    }

    func callKitDidActivateAudio() {
        appendLog("CallKit audio activated")
        callKitAudioActive = true
        if lanActive {
            lan.startAudio()
        }
        if bleActive {
            guard usingCallKit else {
                // In-app BLE calls (CallKit refused, or Digit answered an
                // incoming call => answeredElsewhere) own their audio session.
                // A late CallKit activation must not tear down their engine.
                pendingCallKitConnected = false
                appendLog("CallKit audio activation ignored for in-app BLE call")
                return
            }
            // The route is final now. Rebuilding the whole engine here (rather
            // than only reinstalling the tap) avoids the input I/O stalling at
            // activation, which previously left audio silent until the
            // watchdog rebuilt it ~10 s later.
            appendLog("BLE audio: rebuilding engine after CallKit activation")
            restartBleAudio()
            // HFSCO is sent by finishBleEngineStart only after AVAudioEngine is
            // running on a validated 4ch mic+HFP route (never before ready).
            if pendingCallKitConnected, callState.isInCall {
                pendingCallKitConnected = false
                callKit.reportConnected()
            }
        }
    }

    func callKitDidDeactivateAudio() {
        appendLog("CallKit audio deactivated")
        callKitAudioActive = false
        pendingCallKitConnected = false
        if lanActive { lan.stopAudio() }
        if RelayLinkMode.current == .bluetooth && !bleActive && callState == .idle {
            RelayLinkManager.shared.callEndedAndAudioStopped()
        }
    }

    func callKitDidFail(_ message: String) {
        callKitDiagnostic = message
        lastError = message
        appendLog("CallKit: \(message)")
    }

    func callKitDidLog(_ message: String) {
        appendLog("CallKit: \(message)")
    }
}

// MARK: - Bluetooth relay delegate

extension PhoneModel: RelayLinkDelegate {
    func relayLinkNeedsRepair(_ link: RelayLinkManager, message: String) {
        appendLog("BLE pairing: \(message)")
        if lastError == nil || lastError?.contains("pairing") == true {
            lastError = message
        }
    }

    func relayLink(_ link: RelayLinkManager, ready: Bool) {
        if ready {
            if lastError?.contains("pairing") == true { lastError = nil }
            // A fresh link has not delivered STATE yet: start the watchdog
            // from now instead of the pre-drop timestamp, or the first tick
            // can recycle the link that just came up.
            bleLastStateAt = Date()
            bleLastForceRecycleAt = Date()
            bleReconnectTimer?.invalidate()
            bleReconnectTimer = nil
            // If BLE dropped before HFSCO/SCO_ON could be exchanged, ask the
            // Digit for SCO once the fresh link is ready and our route is valid.
            if bleActive, callState.isInCall, bleEngine != nil, !bleScoConfirmed {
                _ = requestBleHfScoIfReady("link-ready")
            }
            return
        }
        // Never tear the call UI down just because the BLE link blipped. The
        // Digit's call can stay up while the link reconnects, and clearing the
        // UI here is what made an active call disappear. The UI is removed only
        // on an explicit STATE ENDED or when the user ends the call.
        guard bleActive, callState.isInCall else { return }
        bleReconnectTimer?.invalidate()
        bleReconnectTimer = nil
        appendLog("BLE link lost during call; keeping the call UI until the Digit reports ENDED")
    }

    func relayLink(_ link: RelayLinkManager, line: String) {
        if line.hasPrefix("RING ") {
            let parts = line.split(separator: " ")
            if parts.count >= 2,
               let data = Data(base64Encoded: String(parts[1])),
               let number = String(data: data, encoding: .utf8) {
                handleBleIncoming(number)
            }
            return
        }
        guard line.hasPrefix("STATE ") else { return }
        handleBleState(String(line.dropFirst(6)))
    }

    func relayLink(_ link: RelayLinkManager, attestation: [String]) {}
}

/// Shows the connection banners while the app is in the foreground too.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
