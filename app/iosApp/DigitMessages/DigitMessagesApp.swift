import SwiftUI

@main
struct DigitMessagesApp: App {
    @StateObject private var store = SmsStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        SmsNotifier.shared.requestAuthorization()
    }

    var body: some Scene {
        WindowGroup {
            MessagesRootView()
                .environmentObject(store)
                .onChange(of: scenePhase) { _, phase in
                    // Stay connected in the background: iOS shares the one
                    // physical BLE link with the dialer app, and the
                    // bluetooth-central background mode lets the system wake us
                    // for `recv` frames so we can post a notification.
                    if phase == .active { store.start() }
                }
        }
    }
}
