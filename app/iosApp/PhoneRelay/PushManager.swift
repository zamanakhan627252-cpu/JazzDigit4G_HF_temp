import Foundation
import PushKit

/// VoIP pushes are the only way iOS wakes the app for a call after the user
/// swiped it away. iOS requires a CallKit call to be reported for every push,
/// otherwise it terminates the process, so `onPush` must report one
/// synchronously.
final class PushManager: NSObject, PKPushRegistryDelegate {
    static let shared = PushManager()

    var onPush: ((String) -> Void)?
    private var registry: PKPushRegistry?

    func start() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didUpdate credentials: PKPushCredentials,
                      for type: PKPushType) {
        let token = credentials.token.map { String(format: "%02x", $0) }.joined()
        Task { await RelayAccess.shared.registerPushToken(token) }
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didInvalidatePushTokenFor type: PKPushType) {
        Task { await RelayAccess.shared.registerPushToken(nil) }
    }

    func pushRegistry(_ registry: PKPushRegistry,
                      didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType,
                      completion: @escaping () -> Void) {
        let number = (payload.dictionaryPayload["number"] as? String) ?? ""
        onPush?(number)
        completion()
    }
}
