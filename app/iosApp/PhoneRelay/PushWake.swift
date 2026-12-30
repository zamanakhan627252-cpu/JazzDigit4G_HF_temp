import UIKit
import BackgroundTasks

/// Silent APNs (`content-available`) wake path. Unlike PushKit VoIP pushes,
/// this does not require CallKit and can silently trigger a BLE reconnect.
final class PhoneRelayAppDelegate: NSObject, UIApplicationDelegate {
    private static let bleRefreshIdentifier = "com.labnexus.phonerelay.ble.refresh"

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.registerForRemoteNotifications()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.bleRefreshIdentifier, using: nil) { [weak self] task in
            self?.handleBleRefresh(task)
        }
        // Start the CoreBluetooth central in the earliest launch callback so
        // iOS can deliver willRestoreState for a background BLE relaunch.
        if RelayLinkMode.current == .bluetooth {
            RelayLinkManager.shared.start()
        }
        return true
    }

    /// Ask iOS to wake the app later for another BLE reconnect attempt after a
    /// background disconnect could not be recovered in the ~30 s window.
    static func scheduleBleRefresh() {
        guard !RelayLinkManager.shared.needsPairingRepair else {
            prbleLog("bg.refresh skip (needs pairing repair)")
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: bleRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            prbleLog("bg.refresh scheduled")
        } catch {
            prbleLog("bg.refresh submit failed \(error.localizedDescription)")
        }
    }

    private func handleBleRefresh(_ task: BGTask) {
        prbleLog("bg.refresh run")
        var finished = false
        let finish: (Bool) -> Void = { ok in
            guard !finished else { return }
            finished = true
            task.setTaskCompleted(success: ok)
            if !ok { PhoneRelayAppDelegate.scheduleBleRefresh() }
        }
        task.expirationHandler = { finish(false) }
        if RelayLinkManager.shared.needsPairingRepair {
            prbleLog("bg.refresh skip (needs pairing repair)")
            finish(true)
            return
        }
        // BGTask handlers can run before the main run loop is fully active;
        // hop to main so the central/UIApplication state is valid.
        DispatchQueue.main.async {
            RelayLinkManager.shared.wake()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            let up = RelayLinkManager.shared.isReady
            if up { prbleLog("bg.refresh connected") }
            finish(up)
        }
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
