import SwiftUI
import UIKit

/// Contacts, matching the system Phone app: back chevron, inline title, "+",
/// the "My Card" row and the same empty state.
struct ContactsView: View {
    @EnvironmentObject private var model: PhoneModel
    @AppStorage("selectedTab") private var selectedTab = 3

    @State private var adding = false
    @State private var selectedContact: RelayContact?
    @State private var pendingDelete: RelayContact?
    @AppStorage("myCardName") private var myCardName = ""

    var body: some View {
        NavigationStack {
            Group {
                if model.contacts.isEmpty {
                    emptyState
                } else {
                    List {
                        if !myCardName.isEmpty {
                            Section {
                                myCardRow(myCardName)
                            }
                        }
                        ForEach(model.contacts) { contact in
                            Button {
                                selectedContact = contact
                            } label: {
                                HStack(spacing: 14) {
                                    Monogram(name: contact.name, size: 50)
                                    Text(contact.name)
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                ContactContextMenu(contact: contact, onDelete: { pendingDelete = contact })
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        selectedTab = 0
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        adding = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .navigationDestination(item: $selectedContact) { contact in
                ContactDetailView(contact: contact)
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
                NewContactView()
                    .environmentObject(model)
            }
        }
    }

    private func myCardRow(_ name: String) -> some View {
        HStack(spacing: 12) {
            Monogram(name: name, size: 50)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 19, weight: .semibold))
                Text("My Card")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Text("No Contacts")
                .font(.title3.weight(.semibold))
            Text("Contacts you've added will appear here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Create New Contact") {
                adding = true
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview {
    ContactsView().environmentObject(PhoneModel())
}
