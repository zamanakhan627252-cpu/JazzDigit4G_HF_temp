import UIKit

/// Silent APNs (`content-available`) wake path. Unlike PushKit VoIP pushes,
/// this does not require CallKit and can silently trigger a BLE reconnect.
final class PhoneRelayAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.registerForRemoteNotifications()
        // Start the CoreBluetooth central in the earliest launch callback so
        // iOS can deliver willRestoreState for a background BLE relaunch.
        if RelayLinkMode.current == .bluetooth {
            RelayLinkManager.shared.start()
        }
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        prbleLog("apns.token len=\(token.count)")
        Task { await RelayAccess.shared.registerWakeToken(token) }
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        prbleLog("apns.register.failed \(error.localizedDescription)")
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        let action = (userInfo["action"] as? String) ?? ""
        if action == "ble_wake" {
            prbleLog("apns.wake")
            WatchdogNotification.shared.refresh(force: true)
            RelayLinkManager.shared.wake()
            completionHandler(.newData)
        } else {
            completionHandler(.noData)
        }
    }
}
