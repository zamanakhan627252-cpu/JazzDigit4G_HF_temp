import SwiftUI

/// Root of the SMS companion: conversations stored on this iPhone.
struct MessagesRootView: View {
    @EnvironmentObject private var store: SmsStore
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Messages")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) { banner }
                .sheet(isPresented: $showSettings) {
                    MessagesSettingsView().environmentObject(store)
                }
                .onAppear { store.start() }
        }
    }

    @ViewBuilder
    private var banner: some View {
        if !store.linkUp {
            Label("SIM phone not connected", systemImage: "antenna.radiowaves.left.and.right.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.thinMaterial)
        } else if !store.attested {
            Label("Verifying the SIM phone…", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.thinMaterial)
        } else if let notice = store.notice {
            Text(notice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.thinMaterial)
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.threads.isEmpty {
            emptyState
        } else {
            List {
                Section {
                    ForEach(store.threads) { thread in
                        NavigationLink {
                            ConversationView(thread: thread)
                        } label: {
                            ThreadRow(thread: thread, sims: store.sims)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.deleteLocal(thread: thread.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                } footer: {
                    Text("Messages are stored on this iPhone. Deleting a conversation removes it from this iPhone only — the SIM phone keeps its copy.")
                }
            }
            .listStyle(.plain)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "message")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(store.messages.isEmpty ? "No messages on this iPhone" : "No messages")
                .font(.headline)
            Text("Messages you sync or receive are kept on this iPhone. Deleting them here never deletes them from the SIM phone.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                store.syncFromDigit()
            } label: {
                HStack(spacing: 6) {
                    if store.syncing { ProgressView().controlSize(.small) }
                    Text(store.syncing ? "Syncing…" : "Sync messages from SIM phone")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.attested || store.syncing)
            Text(store.attested ? "Fetch the messages already stored on the SIM phone."
                                : "Waiting for the SIM phone link…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Settings

struct MessagesSettingsView: View {
    @EnvironmentObject private var store: SmsStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDeleteAll = false
    @State private var peers: [LanSmsPeer] = []
    @State private var scanning = false
    @State private var discoveryNote = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Connection") {
                    Picker("Link", selection: $store.linkMode) {
                        Text("Bluetooth (Digit)").tag(SmsLinkMode.bluetooth)
                        Text("Wi-Fi (A04)").tag(SmsLinkMode.wifi)
                    }
                    LabeledContent("Status", value: linkText)
                    if store.linkMode == .wifi {
                        wifiControls
                    }
                }

                Section("SIM phone") {
                    if store.sims.isEmpty {
                        Text("No SIM information yet — sync once connected.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.sims) { sim in
                            LabeledContent(sim.name, value: sim.subtitle.isEmpty ? "—" : sim.subtitle)
                        }
                    }
                }

                Section {
                    Button {
                        store.syncFromDigit()
                    } label: {
                        HStack {
                            Label("Sync messages from SIM phone", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if store.syncing { ProgressView() }
                        }
                    }
                    .disabled(!store.attested || store.syncing)
                    if let last = store.lastSyncAt {
                        LabeledContent("Last sync", value: last.formatted(date: .abbreviated, time: .shortened))
                    }
                } footer: {
                    Text("Downloads the messages stored on the SIM phone into this iPhone. Messages already on this iPhone are kept, and messages you deleted here are not restored.")
                }

                Section {
                    LabeledContent("Stored on this iPhone", value: "\(store.messages.count)")
                    Button("Delete all messages from this iPhone", role: .destructive) {
                        confirmDeleteAll = true
                    }
                    .disabled(store.messages.isEmpty)
                } footer: {
                    Text("Deleting removes messages from this iPhone only. The SIM phone keeps its own copy.")
                }
            }
            .navigationTitle("Messages Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete all messages from this iPhone?",
                isPresented: $confirmDeleteAll,
                titleVisibility: .visible
            ) {
                Button("Delete from this iPhone", role: .destructive) { store.deleteAllLocal() }
            } message: {
                Text("The SIM phone keeps its own copy of every message.")
            }
        }
    }

    @ViewBuilder
    private var wifiControls: some View {
        HStack(spacing: 8) {
            if scanning { ProgressView().controlSize(.small) }
            Text(discoveryNote.isEmpty ? "Find the A04 PhoneRelay dialer on this Wi-Fi." : discoveryNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        Button("Find SIM phone") { discover() }
            .disabled(scanning)
        ForEach(peers) { peer in
            Button {
                store.lanHost = peer.host
                store.connectLan()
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
            .disabled(store.linkUp)
        }
        TextField("SIM phone IP address", text: $store.lanHost)
            .keyboardType(.numbersAndPunctuation)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        SecureField("Pairing code (optional)", text: $store.lanToken)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        HStack {
            Button(store.linkUp ? "Reconnect" : "Connect") {
                store.connectLan()
            }
            .disabled(store.lanHost.trimmingCharacters(in: .whitespaces).isEmpty)
            Spacer()
            if store.linkUp {
                Button("Disconnect", role: .destructive) { store.disconnectLan() }
            }
        }
    }

    private func discover() {
        scanning = true
        discoveryNote = "Searching for SIM phones…"
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                LanSmsDiscovery.scan()
            }.value
            peers = found
            scanning = false
            switch found.count {
            case 0:
                discoveryNote = "No SIM phone found. Is the A04 on the same Wi-Fi with PhoneRelay running?"
            case 1:
                discoveryNote = "Found \(found[0].name) at \(found[0].host)."
                store.lanHost = found[0].host
            default:
                discoveryNote = "Found \(found.count) SIM phones."
            }
        }
    }

    private var linkText: String {
        if !store.linkUp { return "Not connected" }
        return store.attested ? "Connected" : "Verifying…"
    }
}

// MARK: - Thread row

private struct ThreadRow: View {
    let thread: SmsThread
    let sims: [SmsSim]

    private var sim: SmsSim? {
        guard let sid = thread.lastSim else { return nil }
        return sims.first { $0.sid == sid }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.15))
                    .frame(width: 38, height: 38)
                Text(initials)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(thread.address.isEmpty ? "Unknown" : thread.address)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let last = thread.last {
                        Text(SmsFormat.stamp(last.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 6) {
                    if let sim = sim {
                        SimBadge(text: sim.name)
                    }
                    Text(thread.last?.text.replacingOccurrences(of: "\n", with: " ") ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if thread.unread > 0 {
                        Text("\(thread.unread)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue, in: Capsule())
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var initials: String {
        let digits = thread.address.filter { $0.isNumber }
        if !digits.isEmpty { return String(digits.suffix(2)) }
        return String(thread.address.prefix(2)).uppercased()
    }
}

// MARK: - Conversation

struct ConversationView: View {
    let thread: SmsThread

    @EnvironmentObject private var store: SmsStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var marked = Set<Int>()
    @FocusState private var focused: Bool

    private var messages: [SmsMessage] { store.messages(in: thread.id) }

    private var sendSim: SmsSim? {
        store.sims.first { $0.sid == store.sendSim }
    }

    var body: some View {
        VStack(spacing: 0) {
            if messages.isEmpty {
                Spacer()
                Text("Message deleted from this iPhone.")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(messages) { message in
                            Bubble(
                                message: message,
                                sim: store.sims.first { $0.sid == message.sid }
                            )
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .id(message.id)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    store.deleteLocal(ids: [message.id])
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    store.deleteLocal(ids: [message.id])
                                } label: {
                                    Label("Delete from this iPhone", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .onAppear { scrollToEnd(proxy, animated: false) }
                    .onChange(of: messages.count) { _, _ in scrollToEnd(proxy, animated: true) }
                }
            }

            Text("Deleting a message removes it from this iPhone only — the SIM phone keeps its copy.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.top, 4)

            composer
        }
        .navigationTitle(thread.address.isEmpty ? "Unknown" : thread.address)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { markRead() }
        .onChange(of: messages.count) { _, _ in markRead() }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = messages.last else { return }
        if animated {
            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
        } else {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    /// Mark unread inbound messages read on the Digit and locally, once each.
    private func markRead() {
        let unread = messages
            .filter { $0.incoming && !($0.read ?? true) && !marked.contains($0.id) }
            .map(\.id)
        guard !unread.isEmpty else { return }
        marked.formUnion(unread)
        store.markRead(unread)
    }

    private var composer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    ForEach(store.sims) { sim in
                        Button {
                            store.sendSim = sim.sid
                        } label: {
                            Label(
                                sim.short,
                                systemImage: sim.sid == store.sendSim
                                    ? "checkmark.circle.fill" : "circle"
                            )
                        }
                    }
                } label: {
                    SimBadge(text: sendSim?.name ?? "SIM")
                }
                .disabled(store.sims.isEmpty)

                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)

                Button {
                    let body = draft
                    draft = ""
                    store.send(to: thread.address, body: body)
                } label: {
                    Image(systemName: store.sending ? "hourglass.circle" : "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(
                    draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !store.attested
                    || store.sending
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }
}

// MARK: - Pieces

struct SimBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.15), in: Capsule())
    }
}

private struct Bubble: View {
    let message: SmsMessage
    let sim: SmsSim?

    var body: some View {
        HStack {
            if !message.incoming { Spacer(minLength: 44) }

            VStack(alignment: message.incoming ? .leading : .trailing, spacing: 3) {
                Text(message.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        message.incoming ? Color.secondary.opacity(0.15) : Color.blue,
                        in: RoundedRectangle(cornerRadius: 14)
                    )
                    .foregroundStyle(message.incoming ? Color.primary : Color.white)
                    .textSelection(.enabled)

                HStack(spacing: 4) {
                    if let sim = sim {
                        Text(message.incoming ? "via \(sim.name)" : "sent \(sim.name)")
                    }
                    Text(SmsFormat.stamp(message.date))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            if message.incoming { Spacer(minLength: 44) }
        }
    }
}

#Preview {
    MessagesRootView().environmentObject(SmsStore())
}
