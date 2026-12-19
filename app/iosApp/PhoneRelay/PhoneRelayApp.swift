import SwiftUI

@main
struct PhoneRelayApp: App {
    @UIApplicationDelegateAdaptor(PhoneRelayAppDelegate.self) private var appDelegate
    @StateObject private var model = PhoneModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onAppear {
                    // S2: BLE is the always-on command carrier and the wake-up
                    // path for the device. Only run it when Bluetooth is the
                    // selected link; Wi-Fi phones use the LAN client instead.
                    if RelayLinkMode.current == .bluetooth {
                        RelayLinkManager.shared.start()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        model.appBecameActive()
                    case .background:
                        model.appDidEnterBackground()
                    default:
                        break
                    }
                }
        }
    }
}
