import SwiftUI
import UIKit

/// App settings.
///
/// Only what is needed to use the Wi-Fi SIM phone: its status, how calls are
/// shown, and diagnostics.
struct RelaySettingsView: View {
    @EnvironmentObject private var model: PhoneModel
    @ObservedObject private var relay = RelayAccess.shared
    @ObservedObject private var auth = GoogleAuth.shared
    @ObservedObject private var ble = RelayLinkManager.shared
    @ObservedObject private var loopback = HeadsetLoopback.shared
    @AppStorage("relayLinkMode") private var linkModeRaw = RelayLinkMode.defaultRawValue
    @AppStorage("myCardName") private var myCardName = ""
    @State private var accessError: String?
    @State private var confirmSignOut = false
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var activationCode = ""
    @State private var activating = false

    private var lanConfigured: Bool {
        !(UserDefaults.standard.string(forKey: "lanSimHost") ?? "").isEmpty
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: relay.planLine())

                if !relay.isAllowed, relay.snapshot.registered {
                    Button("Check access") {
                        Task {
                            accessError = await relay.refreshAccess()
                            model.relayAccessChecked()
                        }
                    }
                    .disabled(auth.busy)
                }

                if auth.isSignedIn {
                    LabeledContent("Signed in", value: auth.email ?? "")
                }

                if !relay.snapshot.registered {
                    if auth.isSignedIn {
                        Button("Check access") {
                            Task {
                                accessError = await relay.login()
                                model.relayAccessChecked()
                            }
                        }
                    } else {
                        Button {
                            Task {
                                await auth.signInWithApple()
                                if auth.isSignedIn {
                                    accessError = await relay.login()
                                    model.relayAccessChecked()
                                }
                            }
                        } label: {
                            Label("Sign in with Apple", systemImage: "apple.logo")
                        }
                        .disabled(auth.busy)

                        if let authError = auth.lastError {
                            Text(authError).font(.footnote).foregroundStyle(.red)
                        }
                    }

                    if let accessError {
                        Text(accessError).font(.footnote).foregroundStyle(.red)
                    }
                }

                if auth.isSignedIn {
                    Button {
                        confirmSignOut = true
                    } label: {
                        Text("Sign out")
                    }

                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Text(deleting ? "Deleting…" : "Delete account")
                    }
                    .disabled(deleting)
                }
            } header: {
                Text("Relay")
            } footer: {
                Text("Relay access is set up for your account. The same account covers both phones.")
            }
            .confirmationDialog("Delete your account?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete account", role: .destructive) {
                    Task {
                        deleting = true
                        if let error = await relay.deleteAccount() {
                            accessError = error
                        } else {
                            auth.signOut()
                            model.relayAccessChecked()
                            accessError = nil
                        }
                        deleting = false
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes your account and relay access. It cannot be undone.")
            }
            .confirmationDialog("Sign out?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) {
                    // Clears the Supabase session, the device token and the
                    // cached status: this phone is not provisioned until the
                    // account signs in again.
                    auth.signOut()
                    model.relayAccessChecked()
                    accessError = nil
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Relay access stays with your account. Sign in again to use this phone.")
            }

            if !relay.snapshot.registered {
                Section {
                    DisclosureGroup("Have an activation code?") {
                        TextField("Code from your provider", text: $activationCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                        Button {
                            Task {
                                activating = true
                                if let error = await relay.activate(code: activationCode) {
                                    accessError = error
                                } else {
                                    activationCode = ""
                                    accessError = nil
                                    model.relayAccessChecked()
                                }
                                activating = false
                            }
                        } label: {
                            Text(activating ? "Activating…" : "Activate")
                        }
                        .disabled(activating ||
                                  activationCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } footer: {
                    Text("Only needed if you bought a plan offline and were given a code. Otherwise sign in with Apple.")
                }
            }

            Section {
                Picker("Relay link", selection: $linkModeRaw) {
                    ForEach(RelayLinkMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                LabeledContent("Status", value: linkStatus)
            } header: {
                Text("Link")
            } footer: {
                Text("The status icon follows the selected link. Bluetooth connects directly to the Digit; Wi-Fi uses a rooted Android SIM phone on the same network, such as an A04.")
            }

            Section {
                LabeledContent("Status", value: lanStatus)
                if !relay.snapshot.allowed {
                    Text("Relay access is required. Tap Check access or grant a plan on this account.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if model.lan.connected {
                    if !model.lan.peerName.isEmpty {
                        LabeledContent("SIM phone", value: model.lan.peerName)
                    }
                    if !model.lan.sims.isEmpty {
                        LabeledContent(
                            "SIMs",
                            value: model.lan.sims.map(\.label).joined(separator: ", ")
                        )
                    }
                }
                NavigationLink("Pair / connect SIM phone") {
                    LanSimView()
                }
            } header: {
                Text("Wi-Fi SIM phone")
            } footer: {
                Text("Calls to its SIMs go over Wi-Fi. Pick one in the keypad's SIM selector and dial as usual.")
            }

            Section {
                if model.lan.sims.isEmpty {
                    Text("No SIMs reported yet")
                        .foregroundStyle(.secondary)
                } else {
                    Picker(
                        "Default SIM",
                        selection: Binding(
                            get: { model.selectedLanSubId ?? model.lan.sims.first?.subId ?? -1 },
                            set: { model.selectedLanSubId = $0 == -1 ? nil : $0 }
                        )
                    ) {
                        ForEach(model.lan.sims) { sim in
                            Text(sim.label).tag(sim.subId)
                        }
                    }
                }
            } header: {
                Text("Calling")
            } footer: {
                Text("The SIM used when you dial from the keypad.")
            }

            Section {
                LabeledContent("App", value: "\(PhoneModel.appVersion) (\(PhoneModel.appBuild))")
                LabeledContent("iOS", value: UIDevice.current.systemVersion)
                NavigationLink("Connection log") {
                    RelayLogView()
                }
                LogShareButton()
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("Share this file when reporting a problem: it includes build, link state and the Wi-Fi link log.")
            }

            Section {
                TextField("My Card name", text: $myCardName)
            } header: {
                Text("My Card")
            } footer: {
                Text("Shown at the top of Contacts.")
            }

            Section {
                Picker("Earpiece output channel", selection: $model.earpieceChannel) {
                    Text("Channel 2").tag(2)
                    Text("Channel 3").tag(3)
                }
                .pickerStyle(.segmented)
                HStack(spacing: 12) {
                    Image(systemName: "ear")
                    Slider(value: $model.earpieceVolume, in: 0.05...1.0)
                        .accessibilityLabel("Earpiece volume")
                    Text("\(Int((model.earpieceVolume * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Image(systemName: "speaker.wave.2")
                    Slider(value: $model.speakerVolume, in: 0.05...1.0)
                        .accessibilityLabel("Speaker volume")
                    Text("\(Int((model.speakerVolume * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                Text("Saved levels are applied to the iPhone volume bar once when a call starts in that mode. After that, adjust freely with the side buttons. Both are used as the defaults for future calls.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Earpiece routing")
            } footer: {
                Text("Run the headset loopback channel test below to find which built-in channel reaches the earpiece. Channel 3 is the default on iPhone SE 2; use Channel 2 if the test shows the opposite.")
            }

            Section {
                Button(loopback.running ? "Stop headset loopback" : "Start headset loopback") {
                    if loopback.running { loopback.stop() } else { loopback.start() }
                }
                .buttonStyle(.borderedProminent)
                if loopback.running {
                    Button(loopback.toneLabel) {
                        loopback.cycleTone()
                    }
                    Button(loopback.muteToHeadset ? "Unmute app → headset" : "Mute app → headset") {
                        loopback.muteToHeadset.toggle()
                    }
                    Button(loopback.muteToSpeaker ? "Unmute headset → iPhone" : "Mute headset → iPhone") {
                        loopback.muteToSpeaker.toggle()
                    }
                    LabeledContent("iPhone mic", value: String(format: "%.4f", loopback.micLevel))
                    LabeledContent("Headset mic", value: String(format: "%.4f", loopback.headsetMicLevel))
                    Button(loopback.swapped ? "Use normal speaker/headset order" : "Swap speaker/headset order") {
                        loopback.setSwapped(!loopback.swapped)
                    }
                    Button("Tone on built-in channel 2 only") {
                        loopback.testBuiltInChannel(2)
                    }
                    Button("Tone on built-in channel 3 only") {
                        loopback.testBuiltInChannel(3)
                    }
                    if loopback.builtInChannel >= 0 {
                        Button("Stop built-in channel test") {
                            loopback.stopBuiltInChannel()
                        }
                    }
                    Text(loopback.mapText).font(.caption2).foregroundStyle(.secondary)
                }
                Text(loopback.status).font(.footnote)
            } header: {
                Text("Headset loopback")
            } footer: {
                Text("Connect a Bluetooth headset with a microphone. The iPhone mic is played in the headset and the headset mic is played in the iPhone speaker. Use earbuds: this is a live loop. The built-in channel buttons play a tone on one built-in channel with the other and the headset silenced.")
            }

            #if DEBUG
            Section("Debug") {
                Button("Simulate incoming call") {
                    model.simulateIncoming()
                }
            }
            #endif
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .task { await relay.heartbeat() }
    }

    private var linkMode: RelayLinkMode { RelayLinkMode(rawValue: linkModeRaw) ?? .bluetooth }

    private var linkStatus: String {
        switch linkMode {
        case .bluetooth: return ble.isReady ? "Connected" : "Not connected"
        case .wifi: return lanStatus
        }
    }

    private var lanStatus: String {
        if model.lan.connected {
            return "Connected" + (model.lan.peerName.isEmpty ? "" : " to \(model.lan.peerName)")
        }
        return lanConfigured ? "Not connected" : "Not paired"
    }
}

struct RelayLogView: View {
    @EnvironmentObject private var model: PhoneModel
    @State private var copied = false

    var body: some View {
        ScrollView {
            Text(model.logLines.isEmpty ? "No log entries yet." : model.logLines.joined(separator: "\n"))
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Connection log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = model.logText()
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                LogShareButton(label: "Share", iconOnly: true)
                Button("Clear") { model.clearLog() }
            }
        }
    }
}

/// Shares the full diagnostics bundle (header + log) through the system share
/// sheet so it can be AirDropped, mailed or pasted without Xcode.
struct LogShareButton: View {
    @EnvironmentObject private var model: PhoneModel
    private let label: String
    private let iconOnly: Bool

    @State private var sharing = false
    @State private var items: [Any] = []

    init(label: String = "Share diagnostics log", iconOnly: Bool = false) {
        self.label = label
        self.iconOnly = iconOnly
    }

    var body: some View {
        Button {
            if let url = model.logFileURL() {
                items = [url]
            } else {
                items = [model.logText()]
            }
            sharing = true
        } label: {
            if iconOnly {
                Image(systemName: "square.and.arrow.up")
            } else {
                Label(label, systemImage: "square.and.arrow.up")
            }
        }
        .sheet(isPresented: $sharing) {
            ActivityView(items: items)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        RelaySettingsView().environmentObject(PhoneModel())
    }
}
