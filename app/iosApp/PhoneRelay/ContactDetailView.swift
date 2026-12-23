import Contacts
import SwiftUI
import UIKit

/// Contact card, styled like the system Contacts app: gradient background,
/// big monogram, quick actions and glassy detail cards.
struct ContactDetailView: View {
    @EnvironmentObject private var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    let contact: RelayContact

    @State private var editing = false
    @State private var details: CNContact?
    @State private var notice: String?

    private var current: RelayContact {
        model.contacts.first { $0.id == contact.id } ?? contact
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.45, green: 0.52, blue: 0.73),
                    Color(red: 0.31, green: 0.33, blue: 0.58),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 18) {
                    Monogram(name: current.name, size: 130)
                        .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: 1))
                        .padding(.top, 10)

                    Text(current.name)
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 24) {
                        action("message.fill") { open("sms:") }
                        action("phone.fill") { model.call(current.number) }
                        action("video.fill") { open("facetime://") }
                        action("envelope.fill") { open("mailto:") }
                    }

                    infoCard
                    notesCard
                    systemFields
                    actionsCard
                    extraCard

                    Color.clear.frame(height: 96)
                }
                .padding(.horizontal, 16)
            }
        }
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { editing = true }
            }
        }
        .sheet(isPresented: $editing) {
            EditContactView(contact: current)
                .environmentObject(model)
        }
        .onAppear { details = model.systemContact(current) }
        .onChange(of: model.contacts) { _, _ in details = model.systemContact(current) }
        .alert(
            "PhoneRelay",
            isPresented: Binding(
                get: { notice != nil },
                set: { if !$0 { notice = nil } }
            )
        ) {
            Button("OK") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    private func action(_ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 62, height: 62)
                .background(.white.opacity(0.16), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private var infoCard: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("mobile")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.7))
                Text(current.number)
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
            }
            Spacer()
            Button {
                model.call(current.number)
            } label: {
                Image(systemName: "phone.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var notesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Notes")
                .font(.system(size: 17))
                .foregroundStyle(.white)
            Text(model.note(for: current).isEmpty ? "No notes" : model.note(for: current))
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    @ViewBuilder
    private var systemFields: some View {
        if let details {
            if !details.emailAddresses.isEmpty {
                fieldCard(
                    title: "email",
                    value: details.emailAddresses.map { $0.value as String }.joined(separator: ", ")
                )
            }
            if !details.urlAddresses.isEmpty {
                fieldCard(
                    title: "url",
                    value: details.urlAddresses.map { $0.value as String }.joined(separator: ", ")
                )
            }
            if let address = details.postalAddresses.first?.value {
                fieldCard(
                    title: "address",
                    value: CNPostalAddressFormatter.string(from: address, style: .mailingAddress)
                        .replacingOccurrences(of: "\n", with: ", ")
                )
            }
            if let birthday = details.birthday {
                fieldCard(title: "birthday", value: birthdayText(birthday))
            }
        }
    }

    private func fieldCard(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.7))
            Text(value)
                .font(.system(size: 17))
                .foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func birthdayText(_ components: DateComponents) -> String {
        var parts: [String] = []
        if let month = components.month, let day = components.day {
            parts.append(String(format: "%02d/%02d", month, day))
        }
        if let year = components.year {
            parts.append(String(year))
        }
        return parts.joined(separator: "/")
    }

    private var actionsCard: some View {
        VStack(spacing: 0) {
            ShareLink(item: current.number) {
                row("Share Contact")
            }
            Divider().overlay(.white.opacity(0.2)).padding(.leading, 16)
            Button {
                model.toggleFavorite(current)
            } label: {
                row(model.isFavorite(current) ? "Remove from Favourites" : "Add to Favourites")
            }
        }
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var extraCard: some View {
        VStack(spacing: 0) {
            Button { notice = "Not available yet." } label: { row("Remove as Downtime Contact") }
            Divider().overlay(.white.opacity(0.2)).padding(.leading, 16)
            Button { notice = "Not available yet." } label: { row("Add to Emergency Contacts") }
            Divider().overlay(.white.opacity(0.2)).padding(.leading, 16)
            Button { model.toggleBlocked(current) } label: {
                row(model.isBlocked(current) ? "Unblock Contact" : "Block Contact")
            }
        }
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func row(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 17))
                .foregroundStyle(.white)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    private func open(_ scheme: String) {
        let digits = current.number.filter(\.isNumber)
        guard let url = URL(string: scheme + digits) else { return }
        UIApplication.shared.open(url)
    }
}

/// Long-press menu for a contact, matching the system one.
struct ContactContextMenu: View {
    @EnvironmentObject private var model: PhoneModel
    let contact: RelayContact
    var onDelete: (() -> Void)? = nil

    @AppStorage("myCardName") private var myCardName = ""

    var body: some View {
        Button { open("sms:") } label: { Label("Message", systemImage: "message") }
        Button { model.call(contact.number) } label: { Label("Call", systemImage: "phone") }
        Button { open("facetime://") } label: { Label("Video", systemImage: "video") }
        Divider()
        Button {
            UIPasteboard.general.string = contact.number
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        ShareLink(item: contact.number) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        Divider()
        Button {
            myCardName = contact.name
        } label: {
            Label("Make This My Card", systemImage: "person.crop.circle")
        }
        Divider()
        Button(role: .destructive) {
            onDelete?()
        } label: {
            Label("Delete Contact", systemImage: "trash")
        }
    }

    private func open(_ scheme: String) {
        let digits = contact.number.filter(\.isNumber)
        guard let url = URL(string: scheme + digits) else { return }
        UIApplication.shared.open(url)
    }
}

/// Minimal edit sheet for a contact's name and number.
struct EditContactView: View {
    @EnvironmentObject private var model: PhoneModel
    @Environment(\.dismiss) private var dismiss

    let contact: RelayContact
    @State private var name: String
    @State private var number: String

    init(contact: RelayContact) {
        self.contact = contact
        _name = State(initialValue: contact.name)
        _number = State(initialValue: contact.number)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                TextField("Phone", text: $number)
                    .keyboardType(.phonePad)
            }
            .navigationTitle("Edit Contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        let trimmedName = name.trimmingCharacters(in: .whitespaces)
                        let trimmedNumber = number.trimmingCharacters(in: .whitespaces)
                        guard !trimmedName.isEmpty, !trimmedNumber.isEmpty else { return }
                        model.updateContact(contact, name: trimmedName, number: trimmedNumber)
                        dismiss()
                    }
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        ContactDetailView(contact: RelayContact(name: "Abbu G", number: "0312 9564496"))
            .environmentObject(PhoneModel())
    }
}

/// Centred delete confirmation matching the system card: the question and two
/// rounded grey buttons inside one elevated panel.
struct DeleteContactDialog: View {
    let name: String
    let onDelete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.12)
                .ignoresSafeArea()
                .onTapGesture(perform: onCancel)

            VStack(alignment: .leading, spacing: 20) {
                Text("Are you sure you want to delete the card for \"\(name)\"?")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.top, 8)

                VStack(spacing: 10) {
                    Button(action: onDelete) {
                        Text("Delete Contact")
                            .font(.system(size: 20))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color(.systemGray5), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button(action: onCancel) {
                        Text("Cancel")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color(.systemGray5), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
            .padding(.horizontal, 24)
        }
    }
}
