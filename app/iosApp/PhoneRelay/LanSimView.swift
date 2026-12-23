import SwiftUI

/// Connects the iPhone to a rooted Android SIM phone running LanSimDaemon.
///
/// This is only the pairing screen: once connected, the SIM phone's SIMs
/// appear in the keypad's SIM selector and calls are dialled from there like
/// any other SIM.
struct LanSimView: View {
    @EnvironmentObject private var model: PhoneModel
    @ObservedObject private var relay = RelayAccess.shared
    @AppStorage("lanSimHost") private var host = ""
    @State private var pairingToken: String =
        KeychainStore.string("lanPairingToken")
        ?? UserDefaults.standard.string(forKey: "lanPairingToken") ?? ""
    @State private var peers: [LanSimPeer] = []
    @State private var scanning = false
    @State private var discoveryNote = ""

    private var lan: LanSimClient { model.lan }

    var body: some View {
        Form {
            if !relay.isAllowed {
                Section {
                    Text(relay.trialExhausted
                         ? "Your free trial is used up. Purchase a plan to keep using PhoneRelay."
                         : "This account has no relay access. Purchase a plan, or tap Check access once it is activated.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Button("Check access") {
                        Task {
                            await relay.refreshAccess()
                            model.relayAccessChecked()
                        }
                    }
                }
            }
            Section("SIM phone") {
                LabeledContent("Status", value: lan.connected
                               ? "connected to \(lan.peerName.isEmpty ? host : lan.peerName)"
                               : "not connected")

                HStack(spacing: 8) {
                    if scanning {
                        ProgressView().controlSize(.small)
                    }
                    Text(discoveryNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                ForEach(peers) { peer in
                    Button {
                        host = peer.host
                        lan.connect(host: peer.host, token: pairingToken)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.name)
                                Text(peer.host)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                    .disabled(lan.connected)
                }

                HStack {
                    Button("Find SIM phone") { Task { await discover() } }
                        .disabled(scanning || lan.connected)
                    Button("Disconnect") { lan.disconnect() }
                        .disabled(!lan.connected)
                }

                TextField("IP address", text: $host)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button("Connect") { lan.connect(host: host, token: pairingToken) }
                    .disabled(host.isEmpty || lan.connected || scanning)

                if !host.isEmpty {
                    Button("Forget SIM phone", role: .destructive) {
                        host = ""
                        model.forgetLanSimPhone()
                    }
                }
            }

            if lan.connected {
                Section("SIMs on the SIM phone") {
                    if lan.sims.isEmpty {
                        Text("None reported yet").foregroundStyle(.secondary)
                    }
                    ForEach(lan.sims) { sim in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sim.label)
                            if !sim.number.isEmpty {
                                Text(sim.number)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                    Text("Dial from the keypad and pick one of these SIMs in the SIM selector.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Log") {
                ScrollView {
                    Text(lan.log.joined(separator: "\n"))
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 160)
            }
        }
        .navigationTitle("Wi-Fi SIM phone")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await relay.ensureLanToken()
            if pairingToken.isEmpty, let stored = KeychainStore.string("lanPairingToken") {
                pairingToken = stored
            }
            if !lan.connected && !host.isEmpty {
                lan.connect(host: host, token: pairingToken)
            }
            await discover()
        }
    }

    /// Finds SIM phones and connects when the answer is unambiguous.
    private func discover() async {
        scanning = true
        discoveryNote = "Searching for SIM phones…"
        let found = await Task.detached(priority: .userInitiated) {
            LanSimDiscovery.scan()
        }.value
        peers = found
        scanning = false

        switch found.count {
        case 0:
            discoveryNote = "No SIM phone found. Is LanSimDaemon running and both phones on the same Wi-Fi?"
        case 1:
            let peer = found[0]
            discoveryNote = "Found \(peer.name) at \(peer.host)."
            if !lan.connected, !pairingToken.isEmpty {
                // Safe with the HMAC handshake: the token is never sent, so a
                // spoofed discovery reply cannot capture it.
                host = peer.host
                lan.connect(host: peer.host, token: pairingToken)
            }
        default:
            discoveryNote = "Found \(found.count) SIM phones"
        }
    }
}
