import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: PhoneModel
    @ObservedObject private var relay = RelayAccess.shared
    @ObservedObject private var ble = RelayLinkManager.shared
    @AppStorage("selectedTab") private var selectedTab = 3
    @AppStorage("callLayout") private var layoutRaw = CallLayout.unified.rawValue
    @State private var showOverlapPrompt = false
    @State private var overlapPrompted = false

    @AppStorage("relayLinkMode") private var linkModeRaw = RelayLinkMode.defaultRawValue

    private var linkMode: RelayLinkMode { RelayLinkMode(rawValue: linkModeRaw) ?? .bluetooth }

    private var linkUp: Bool {
        linkMode == .wifi ? model.lan.connected : ble.isReady
    }

    /// Green when the selected carrier is up, red when it is not.
    @ViewBuilder
    private var linkBadge: some View {
        if linkMode == .wifi {
            Image(systemName: linkUp ? "wifi" : "wifi.slash")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(linkUp ? Color.green : Color.red)
        } else {
            BluetoothGlyph()
                .stroke(linkUp ? Color.green : Color.red,
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .frame(width: 11, height: 15)
        }
    }

    private var classic: Bool { layoutRaw == CallLayout.classic.rawValue }

    var body: some View {
        TabView(selection: $selectedTab) {
            // Use the long-standing .tabItem API: the iOS 27 `Tab(...)` /
            // `role: .search` API creates a "More" overflow that corrupts the
            // keypad's hit testing (bottom row and tab bar stop responding).
            FavoritesView()
                .tabItem { Label("Favourites", systemImage: "star.fill") }
                .tag(0)
            RecentsView()
                .tabItem { Label("Recents", systemImage: "clock.fill") }
                .tag(1)
            ContactsView()
                .tabItem { Label("Contacts", systemImage: "person.crop.circle.fill") }
                .tag(2)
            KeypadView()
                .tabItem { Label("Keypad", systemImage: "circle.grid.3x3.fill") }
                .tag(3)
            VoicemailView()
                .tabItem { Label("Voicemail", systemImage: "recordingtape") }
                .tag(4)
        }
        .tint(.blue)
        .overlay(alignment: .bottomLeading) {
            // Only while this phone is signed in and authorized: no relay
            // indicator, and no relay link, otherwise.
            if relay.isAllowed {
                linkBadge
                    .padding(.leading, 10)
                    .padding(.bottom, 3)
                    .allowsHitTesting(false)
                    .animation(.easeInOut(duration: 0.2), value: linkUp)
                    .animation(.easeInOut(duration: 0.2), value: linkModeRaw)
            }
        }
        .onChange(of: linkModeRaw) { _, raw in
            // Only one carrier should be actively scanning/connected.
            switch RelayLinkMode(rawValue: raw) ?? .bluetooth {
            case .bluetooth: RelayLinkManager.shared.start()
            case .wifi: RelayLinkManager.shared.stop()
            }
        }
        .onChange(of: layoutRaw) { _, raw in
            if raw != CallLayout.classic.rawValue, selectedTab == 0 || selectedTab == 4 {
                selectedTab = 1
            }
        }
        .fullScreenCover(
            isPresented: Binding(
                get: {
                    // Outgoing Bluetooth calls always use the app's own call
                    // screen: CallKit's green system bar does not present the
                    // call UI in the foreground. Incoming calls keep CallKit.
                    if model.bleActive, model.callState.isInCall, !model.callState.isIncoming {
                        return true
                    }
                    // lanActive covers the window between dialling and the
                    // first active poll: the call screen must appear at once.
                    return !model.usingCallKit && (model.callState.isInCall || model.lanActive)
                },
                set: { _ in }
            )
        ) {
            CallView()
                .environmentObject(model)
                .onAppear { model.note("call screen shown") }
                .onDisappear { model.note("call screen hidden") }
        }
        .alert(
            "PhoneRelay",
            isPresented: Binding(
                get: { model.lastError != nil },
                set: { if !$0 { model.lastError = nil } }
            )
        ) {
            Button("OK") { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "")
        }
        .alert("Check Bluetooth device type", isPresented: $model.showDeviceTypePrompt) {
            Button("Continue") { model.confirmDeviceTypeAndPlaceCall() }
            Button("Cancel", role: .cancel) { model.cancelDeviceTypePrompt() }
        } message: {
            Text("In Settings → Bluetooth → Digit4G-Relay → Device Type, choose Headphone. If it is not Headphone, call audio can loop back (your mic may play in the earpiece). Tap Continue to place the call anyway.")
        }
        .alert("Two phones are using this account", isPresented: $showOverlapPrompt) {
            Button("Use this iPhone") {
                Task {
                    await relay.takeOver()
                    model.relayAccessChecked()
                }
            }
            Button("Not now", role: .cancel) { }
        } message: {
            Text("Only one phone can relay calls at a time. If two stay active the account is blocked. Keep this iPhone and the other phone will be signed out.")
        }
        .onAppear { promptIfOverlap() }
        .onChange(of: relay.snapshot.overlap) { _, _ in promptIfOverlap() }
    }

    /// Shown once per launch, as soon as the account reports a second active
    /// phone. The choice is destructive for the other phone, so it belongs at
    /// app open, not buried in Settings.
    private func promptIfOverlap() {
        guard relay.snapshot.overlap, !overlapPrompted else { return }
        overlapPrompted = true
        showOverlapPrompt = true
    }
}

/// The Bluetooth rune, drawn rather than taken from SF Symbols so it is
/// available on every OS version. Used for the relay link indicator.
struct BluetoothGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width,
                    y: rect.minY + y * rect.height)
        }
        var p = Path()
        // Vertical spine.
        p.move(to: pt(0.5, 0.04))
        p.addLine(to: pt(0.5, 0.96))
        // Upper loop: top -> right shoulder -> left waist.
        p.move(to: pt(0.5, 0.04))
        p.addLine(to: pt(0.86, 0.30))
        p.addLine(to: pt(0.14, 0.66))
        // Lower loop: bottom -> right shoulder -> left waist.
        p.move(to: pt(0.5, 0.96))
        p.addLine(to: pt(0.86, 0.70))
        p.addLine(to: pt(0.14, 0.34))
        return p
    }
}

#Preview {
    ContentView().environmentObject(PhoneModel())
}
