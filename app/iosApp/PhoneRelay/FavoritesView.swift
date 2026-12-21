import SwiftUI
import UIKit

/// Favourites, matching the system Phone app: inline title, "+" to add, plain
/// list of contacts that call on tap.
struct FavoritesView: View {
    @EnvironmentObject private var model: PhoneModel
    @State private var adding = false
    @State private var pendingDelete: RelayContact?

    var body: some View {
        NavigationStack {
            Group {
                if model.favorites.isEmpty {
                    Text("No Favourites")
                        .font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(model.favorites) { contact in
                            Button {
                                model.call(contact.number)
                            } label: {
                                row(contact)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                ContactContextMenu(contact: contact, onDelete: { pendingDelete = contact })
                            }
                        }
                        .onDelete { offsets in
                            let ids = offsets.map { model.favorites[$0].id }
                            model.favorites.removeAll { ids.contains($0.id) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Favourites")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        adding = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }

            .overlay {
                if let contact = pendingDelete {
                    DeleteContactDialog(
                        name: contact.name,
                        onDelete: {
                            model.deleteContact(contact)
                            pendingDelete = nil
                        },
                        onCancel: { pendingDelete = nil }
                    )
                }
            }
            .sheet(isPresented: $adding) {
                FavouritePicker()
                    .environmentObject(model)
            }
        }
    }

    private func row(_ contact: RelayContact) -> some View {
        HStack(spacing: 12) {
            Monogram(name: contact.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(contact.name)
                    .foregroundStyle(.primary)
                Text(contact.number)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
    }
}

/// The contact chooser shown from "+", like the system "Choose a contact to
/// add to Favourites" sheet.
struct FavouritePicker: View {
    @EnvironmentObject private var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(filtered) { contact in
                Button {
                    model.toggleFavorite(contact)
                } label: {
                    HStack(spacing: 12) {
                        Monogram(name: contact.name)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(contact.name)
                                .foregroundStyle(.primary)
                            Text(contact.number)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.isFavorite(contact) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.blue)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
        }
    }

    private var filtered: [RelayContact] {
        model.contacts.filter {
            query.isEmpty
                || $0.name.localizedCaseInsensitiveContains(query)
                || $0.number.localizedCaseInsensitiveContains(query)
        }
    }
}

/// Initials in a soft gradient circle, as the system uses for contact photos.
struct Monogram: View {
    let name: String
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.62, green: 0.71, blue: 0.86),
                                 Color(red: 0.45, green: 0.53, blue: 0.76)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Text(initials)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }

    private var initials: String {
        let parts = name.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first }.map(String.init)
        return letters.joined().uppercased()
    }
}

#Preview {
    FavoritesView().environmentObject(PhoneModel())
}
