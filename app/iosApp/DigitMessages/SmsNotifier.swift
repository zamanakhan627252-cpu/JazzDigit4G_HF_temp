import Foundation
import UserNotifications

/// Local notifications for SMS the Digit pushes while the companion is in the
/// background.
///
/// iOS shares the single physical BLE link between apps (CoreBluetooth keeps a
/// reference-counted connection per peripheral), so the companion can stay
/// connected alongside the dialer and receive `SMS {"t":"recv"}` frames itself —
/// no shared file or App Group is needed.
final class SmsNotifier {
    static let shared = SmsNotifier()

    func requestAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                dmLog("notifications authorized=\(granted) error=\(error?.localizedDescription ?? "none")")
            }
    }

    func post(_ message: SmsMessage) {
        let content = UNMutableNotificationContent()
        content.title = message.address.isEmpty ? "New message" : message.address
        content.body = message.text
        content.sound = .default
        content.threadIdentifier = "sms-\(message.threadKey)"
        if let sid = message.sid {
            content.subtitle = "SIM \(sid + 1)"
        }
        let request = UNNotificationRequest(
            identifier: "sms-\(message.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                dmLog("notify failed: \(error.localizedDescription)")
            }
        }
    }
}
