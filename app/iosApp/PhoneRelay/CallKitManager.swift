import AVFAudio
import CallKit
import Foundation
import UIKit

protocol CallKitManagerDelegate: AnyObject {
    func callKitDidRequestStart(number: String, callUUID: UUID)
    func callKitDidRequestAnswer(callUUID: UUID)
    func callKitDidRequestEnd(callUUID: UUID)
    func callKitDidRequestMute(_ muted: Bool, callUUID: UUID)
    func callKitDidRequestDTMF(_ digit: Character, callUUID: UUID)
    func callKitDidActivateAudio()
    func callKitDidDeactivateAudio()
    func callKitDidFail(_ message: String)
    func callKitDidLog(_ message: String)
}

/// Decodes CallKit errors far enough to tell the difference between a policy
/// refusal (unentitled), a state bug (duplicate UUID) and a generic system
/// failure. The raw domain/code/userInfo is kept because iOS 26 returns errors
/// whose `localizedDescription` is just "the operation couldn't be completed".
enum CallKitDiagnostics {
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var parts = [
            "domain=\(ns.domain)",
            "code=\(ns.code)",
            "desc=\(ns.localizedDescription)",
        ]
        if let meaning = meaning(for: ns) {
            parts.append("meaning=\(meaning)")
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying=\(underlying.domain)/\(underlying.code) \(underlying.localizedDescription)")
        }
        let extra = ns.userInfo
            .filter { $0.key != NSLocalizedDescriptionKey && $0.key != NSUnderlyingErrorKey }
            .map { "\($0.key)=\($0.value)" }
            .sorted()
        if !extra.isEmpty {
            parts.append("userInfo=\(extra.joined(separator: "; "))")
        }
        return parts.joined(separator: " ")
    }

    static var appStateDescription: String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    static var audioSessionDescription: String {
        let session = AVAudioSession.sharedInstance()
        let inputs = session.currentRoute.inputs.map(\.portType.rawValue).joined(separator: ",")
        let outputs = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        return "category=\(session.category.rawValue) mode=\(session.mode.rawValue) in=[\(inputs)] out=[\(outputs)]"
    }

    private static func meaning(for error: NSError) -> String? {
        switch error.domain {
        case "com.apple.CallKit.error.incomingcall":
            switch error.code {
            case 0: return "incoming call: unknown system refusal"
            case 1: return "incoming call: unentitled"
            case 2: return "incoming call: call UUID already exists"
            case 3: return "incoming call: filtered by Do Not Disturb"
            case 4: return "incoming call: filtered by blocklist"
            default: return nil
            }
        case "com.apple.CallKit.error.requesttransaction":
            switch error.code {
            case 0: return "transaction: unknown system refusal"
            case 1: return "transaction: unentitled"
            case 2: return "transaction: call UUID already exists"
            case 3: return "transaction: maximum call groups reached"
            default: return nil
            }
        case "com.apple.CallKit.error":
            switch error.code {
            case 0: return "CallKit generic failure (the provider refused the request)"
            case 1: return "CallKit unentitled"
            default: return nil
            }
        default:
            return nil
        }
    }
}

/// Owns the system call UI. The SIM phone remains the source of truth for call
/// state: CallKit only mirrors what the relay reports.
/// CallKit provides lock-screen ringing, answer/end, audio activation and mute.
///
/// The app no longer *depends* on CallKit: `PhoneModel` keeps its in-app call UI
/// as the source of truth and treats CallKit as an optional ring surface, so a
/// refused `reportNewIncomingCall` can never drop a live relay call.
final class CallKitManager: NSObject {
    weak var delegate: CallKitManagerDelegate?

    private let provider: CXProvider
    private let controller = CXCallController()
    private var activeCallUUID: UUID?
    private var activeNumber: String?
    private var outgoing = false
    private var ended = false
    private var connectedReported = false

    override init() {
        // The call screen shows "<localizedName> Audio". Keep it short so it
        // is not truncated on the lock screen. localizedName is read-only
        // after creation, so it must go through the initializer.
        let configuration = CXProviderConfiguration(localizedName: "Phone")
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        // `.generic` is a fallback so a non-numeric caller ID can never make the
        // whole report invalid.
        configuration.supportedHandleTypes = [.phoneNumber, .generic]
        configuration.includesCallsInRecents = true
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    var currentCallUUID: UUID? { activeCallUUID }
    var currentNumber: String? { activeNumber }
    var hasActiveCall: Bool { activeCallUUID != nil }

    var diagnosticsSummary: String {
        let types = provider.configuration.supportedHandleTypes
            .map { String($0.rawValue) }
            .sorted()
            .joined(separator: ",")
        return "active=\(activeCallUUID?.uuidString ?? "none") outgoing=\(outgoing) ended=\(ended) "
            + "connectedReported=\(connectedReported) handleTypes=[\(types)] "
            + "app=\(CallKitDiagnostics.appStateDescription) "
            + CallKitDiagnostics.audioSessionDescription
    }

    @discardableResult
    func reportIncomingCall(number: String, completion: ((UUID?) -> Void)? = nil) -> UUID? {
        if activeCallUUID != nil {
            delegate?.callKitDidFail("A call is already active")
            completion?(nil)
            return nil
        }

        let raw = number.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw.isEmpty ? "Unknown" : raw

        let uuid = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .phoneNumber, value: value)
        update.localizedCallerName = value
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = true
        update.hasVideo = false

        activeCallUUID = uuid
        activeNumber = value
        outgoing = false
        ended = false
        connectedReported = false

        delegate?.callKitDidLog(
            "reportNewIncomingCall handle=\"\(value)\" uuid=\(uuid.uuidString) \(diagnosticsSummary)"
        )

        provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
            guard let self else { return }
            if let error {
                let detail = CallKitDiagnostics.describe(error)
                self.delegate?.callKitDidLog("reportNewIncomingCall failed: \(detail)")
                self.resetState()
                self.delegate?.callKitDidFail("CallKit could not report the call: \(detail)")
                completion?(nil)
            } else {
                self.delegate?.callKitDidLog("reportNewIncomingCall accepted")
                completion?(uuid)
            }
        }
        return uuid
    }

    func startOutgoingCall(number: String, completion: ((UUID?) -> Void)? = nil) {
        if activeCallUUID != nil {
            delegate?.callKitDidFail("A call is already active")
            completion?(nil)
            return
        }
        let raw = number.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw.isEmpty ? "Unknown" : raw

        let uuid = UUID()
        activeCallUUID = uuid
        activeNumber = value
        outgoing = true
        ended = false
        connectedReported = false

        delegate?.callKitDidLog("startCallAction handle=\"\(value)\" \(diagnosticsSummary)")

        let handle = CXHandle(type: .phoneNumber, value: value)
        let action = CXStartCallAction(call: uuid, handle: handle)
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard let self else { return }
            if let error {
                let detail = CallKitDiagnostics.describe(error)
                self.delegate?.callKitDidLog("CXStartCallAction failed: \(detail)")
                self.resetState()
                self.delegate?.callKitDidFail("Could not start the call: \(detail)")
                completion?(nil)
            } else {
                completion?(uuid)
            }
        }
    }

    func answerActiveCall() {
        guard let uuid = activeCallUUID, !outgoing else { return }
        let action = CXAnswerCallAction(call: uuid)
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard let self else { return }
            if let error {
                let detail = CallKitDiagnostics.describe(error)
                self.delegate?.callKitDidLog("CXAnswerCallAction failed: \(detail)")
                self.delegate?.callKitDidFail("Could not answer the call: \(detail)")
            }
        }
    }

    func endActiveCall() {
        guard let uuid = activeCallUUID else { return }
        let action = CXEndCallAction(call: uuid)
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard let self else { return }
            if let error {
                let detail = CallKitDiagnostics.describe(error)
                self.delegate?.callKitDidLog("CXEndCallAction failed: \(detail)")
                self.delegate?.callKitDidFail("Could not end the call: \(detail)")
            }
        }
    }

    func setMuted(_ muted: Bool) {
        guard let uuid = activeCallUUID else { return }
        let action = CXSetMutedCallAction(call: uuid, muted: muted)
        controller.request(CXTransaction(action: action)) { [weak self] error in
            guard let self else { return }
            if let error {
                self.delegate?.callKitDidLog("CXSetMutedCallAction failed: \(CallKitDiagnostics.describe(error))")
            }
        }
    }

    func reportConnected() {
        guard let uuid = activeCallUUID, !ended, !connectedReported else { return }
        connectedReported = true
        if outgoing {
            provider.reportOutgoingCall(with: uuid, connectedAt: Date())
            delegate?.callKitDidLog("reportOutgoingCall connected \(uuid.uuidString)")
        }
    }

    func reportEnded(reason: CXCallEndedReason = .remoteEnded) {
        guard let uuid = activeCallUUID, !ended else { return }
        ended = true
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
        delegate?.callKitDidLog("reportCall ended reason=\(reason.rawValue)")
        resetState()
    }

    func reportFailedToConnect() {
        reportEnded(reason: .failed)
    }

    private func resetState() {
        activeCallUUID = nil
        activeNumber = nil
        outgoing = false
        ended = false
        connectedReported = false
    }
}

extension CallKitManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        delegate?.callKitDidLog("providerDidReset")
        resetState()
        delegate?.callKitDidDeactivateAudio()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let number = activeNumber else {
            action.fail()
            return
        }
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
        delegate?.callKitDidRequestStart(number: number, callUUID: action.callUUID)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard activeNumber != nil else {
            action.fail()
            return
        }
        delegate?.callKitDidRequestAnswer(callUUID: action.callUUID)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        delegate?.callKitDidRequestEnd(callUUID: action.callUUID)
        ended = true
        resetState()
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        delegate?.callKitDidRequestMute(action.isMuted, callUUID: action.callUUID)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
        if let digit = action.digits.first {
            delegate?.callKitDidRequestDTMF(digit, callUUID: action.callUUID)
        }
        action.fulfill()
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        delegate?.callKitDidLog("didActivate audio \(CallKitDiagnostics.audioSessionDescription)")
        delegate?.callKitDidActivateAudio()
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        delegate?.callKitDidLog("didDeactivate audio")
        delegate?.callKitDidDeactivateAudio()
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        delegate?.callKitDidFail("CallKit action timed out")
        action.fail()
    }
}
