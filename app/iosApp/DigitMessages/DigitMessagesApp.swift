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
                    // Event-driven background BLE: the system wakes us for
                    // `recv` frames so we can post notifications. The store
                    // pauses/releases the GATT session itself for active calls.
                    if phase == .active { store.appBecameActive() }
                }
        }
    }
}
