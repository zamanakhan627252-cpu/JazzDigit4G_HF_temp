import Foundation
import UserNotifications

/// Force-quit fallback.
///
/// iOS will not relaunch a user-force-quit app for BLE or VoIP push (Apple
/// TN3115), so the only way to alert the user is a local notification that the
/// system already holds. While the app is alive we keep rescheduling one
/// notification a full interval ahead; every BLE heartbeat pushes it out again.
/// If the app is force-quit (or otherwise stops running), the last one fires
/// with sound and asks the user to reopen the app.
final class WatchdogNotification {
    static let shared = WatchdogNotification()

    private let identifier = "com.labnexus.phonerelay.forcequit"
    private let interval: TimeInterval = 60          // fire if silent this long
    private let minRefreshGap: TimeInterval = 30      // don't reschedule every PING
    private var lastRefresh = Date.distantPast

    func start() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        refresh(force: true)
    }

    /// Push the watchdog a full interval ahead. Throttled so BLE heartbeats do
    /// not reschedule constantly.
    func refresh(force: Bool = false) {
        let now = Date()
        if !force, now.timeIntervalSince(lastRefresh) < minRefreshGap { return }
        lastRefresh = now

        let content = UNMutableNotificationContent()
        content.title = "PhoneRelay is not connected"
        content.body = "Open PhoneRelay to receive calls again."
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.add(request)
    }

    func cancel() {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [identifier])
    }
}
