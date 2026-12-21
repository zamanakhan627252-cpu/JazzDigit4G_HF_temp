import PhotosUI
import SwiftUI
import UIKit

/// "New Contact", laid out like the system Contacts app on iOS 26: glass
/// close/save buttons, big photo circle, grouped fields and the green "+" rows.
/// Every row works: the green rows reveal a field, the tones open a picker.
struct NewContactView: View {
    @EnvironmentObject private var model: PhoneModel
    @Environment(\.dismiss) private var dismiss

    var initialNumber: String = ""

    init(initialNumber: String = "") {
        self.initialNumber = initialNumber
    }

    private enum ExtraField: String, CaseIterable, Identifiable {
        case phone, email, pronouns, url, address, birthday, date
        case relatedName, socialProfile, instantMessage, verificationCode, note

        var id: String { rawValue }

        var title: String {
            switch self {
            case .phone: "phone"
            case .email: "email"
            case .pronouns: "pronouns"
            case .url: "url"
            case .address: "address"
            case .birthday: "birthday"
            case .date: "date"
            case .relatedName: "related name"
            case .socialProfile: "social profile"
            case .instantMessage: "instant message"
            case .verificationCode: "verification code"
            case .note: "Notes"
            }
        }

        var keyboard: UIKeyboardType {
            switch self {
            case .phone: .phonePad
            case .email: .emailAddress
            case .url: .URL
            default: .default
            }
        }
    }

    @State private var firstName = ""
    @State private var lastName = ""
    @State private var company = ""
    @State private var values: [ExtraField: String] = [:]
    @State private var visible: Set<ExtraField> = []

    @State private var ringtone = "Default"
    @State private var textTone = "Default"

    @State private var saveError: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var photoData: Data?

    private static let tones = [
        "Default", "Reflection", "Apex", "Beacon", "Bulletin", "By The Seaside",
        "Chimes", "Circuit", "Constellation", "Cosmic", "Crickets", "Droplets",
        "Fanfare", "Hillside", "Illuminate", "Opening", "Pulse", "Ripples",
        "Sencha", "Shelter", "Twinkle", "Uplift", "Waves",
    ]

    private var trimmedName: String {
        [firstName, lastName]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private var phoneNumber: String {
        (values[.phone] ?? "").trimmingCharacters(in: .whitespaces)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !phoneNumber.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 8)

            ScrollView {
                VStack(spacing: 18) {
                    photoSection

                    Card {
                        field("First name", text: $firstName)
                        divider
                        field("Last name", text: $lastName)
                        divider
                        field("Company", text: $company)
                    }

                    row(.phone)
                    row(.email)
                    row(.pronouns)

                    toneRow("Ringtone", selection: $ringtone)
                    toneRow("Text Tone", selection: $textTone)

                    row(.url)
                    row(.address)
                    row(.birthday)
                    row(.date)
                    row(.relatedName)
                    row(.socialProfile)
                    row(.instantMessage)

                    notesCard

                    row(.verificationCode)

                    addFieldRow
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 40)
            }
        }
        .background(Color(.systemGroupedBackground))
        .presentationDragIndicator(.visible)
        .alert(
            "Couldn't save",
            isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )
        ) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .onAppear(perform: prefill)
    }

    private var header: some View {
        HStack {
            CircleButton(icon: "xmark") { dismiss() }

            Spacer()

            Text("New Contact")
                .font(.system(size: 19, weight: .semibold))

            Spacer()

            CircleButton(
                icon: "checkmark",
                enabled: canSave,
                filled: canSave
            ) {
                save()
            }
        }
    }

    private var photoSection: some View {
        VStack(spacing: 14) {
            Group {
                if let photoData, let image = UIImage(data: photoData) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [Color(red: 0.62, green: 0.71, blue: 0.86),
                                     Color(red: 0.45, green: 0.53, blue: 0.76)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        Image(systemName: "person.fill")
                            .font(.system(size: 74))
                            .foregroundStyle(.white)
                            .offset(y: 8)
                    }
                }
            }
            .frame(width: 150, height: 150)
            .clipShape(Circle())

            PhotosPicker(selection: $photoItem, matching: .images) {
                Text("Add Photo")
                    .font(.system(size: 17, weight: .semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 4)
        .onChange(of: photoItem) { _, item in
            Task {
                if let data = try? await item?.loadTransferable(type: Data.self) {
                    photoData = data
                }
            }
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(_ field: ExtraField) -> some View {
        if visible.contains(field) {
            Card {
                self.field(field.title, text: binding(field), keyboard: field.keyboard)
            }
        } else {
            AddRow(label: "add \(field.title)") {
                visible.insert(field)
            }
        }
    }

    private var notesCard: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: binding(.note))
                .scrollContentBackground(.hidden)
                .frame(height: 130)
            if (values[.note] ?? "").isEmpty {
                Text("Notes")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var addFieldRow: some View {
        Menu {
            ForEach(availableFields) { field in
                Button(field.title) { visible.insert(field) }
            }
        } label: {
            Text("add field")
                .font(.system(size: 17))
                .foregroundStyle(.blue)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    private var availableFields: [ExtraField] {
        ExtraField.allCases.filter {
            $0 != .note && !visible.contains($0)
        }
    }

    private func toneRow(_ label: String, selection: Binding<String>) -> some View {
        Menu {
            ForEach(Self.tones, id: \.self) { tone in
                Button {
                    selection.wrappedValue = tone
                } label: {
                    if selection.wrappedValue == tone {
                        Label(tone, systemImage: "checkmark")
                    } else {
                        Text(tone)
                    }
                }
            }
        } label: {
            LinkRow(label: label, value: selection.wrappedValue)
        }
    }

    // MARK: - Pieces

    private var divider: some View {
        Divider().padding(.leading, 16)
    }

    private func field(
        _ placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        TextField(placeholder, text: text)
            .font(.system(size: 17))
            .keyboardType(keyboard)
            .textInputAutocapitalization(keyboard == .phonePad || keyboard == .emailAddress || keyboard == .URL
                                         ? .never : .words)
            .autocorrectionDisabled(keyboard == .emailAddress || keyboard == .URL)
            .padding(.horizontal, 16)
            .padding(.vertical, 19)
    }

    private func binding(_ field: ExtraField) -> Binding<String> {
        Binding(
            get: { values[field] ?? "" },
            set: { values[field] = $0 }
        )
    }

    private func prefill() {
        guard !initialNumber.isEmpty else { return }
        values[.phone] = initialNumber
        visible.insert(.phone)
    }

    private func save() {
        guard canSave else { return }
        let error = model.addContact(
            name: trimmedName,
            phone: phoneNumber,
            email: (values[.email] ?? "").trimmingCharacters(in: .whitespaces),
            url: (values[.url] ?? "").trimmingCharacters(in: .whitespaces),
            address: (values[.address] ?? "").trimmingCharacters(in: .whitespaces),
            birthday: (values[.birthday] ?? "").trimmingCharacters(in: .whitespaces),
            note: values[.note] ?? ""
        )
        if let error {
            saveError = error
        } else {
            dismiss()
        }
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

private struct AddRow: View {
    let label: String
    var action: (() -> Void)? = nil

    var body: some View {
        Button {
            action?()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 30, height: 30)
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                }
                Text(label)
                    .font(.system(size: 17))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct LinkRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 14) {
            Text(label)
                .font(.system(size: 17))
                .foregroundStyle(.primary)
            Text(value)
                .font(.system(size: 17))
                .foregroundStyle(.blue)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

private struct CircleButton: View {
    let icon: String
    var enabled: Bool = true
    var filled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(filled ? Color.white : Color.primary)
                .frame(width: 46, height: 46)
                .background(filled ? Color.blue : Color(.secondarySystemGroupedBackground), in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.55)
    }
}

#Preview {
    NewContactView().environmentObject(PhoneModel())
}
