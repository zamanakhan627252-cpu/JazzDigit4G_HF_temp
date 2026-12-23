import SwiftUI

/// The search tab (the detached magnifying-glass button in the system Phone
/// app). Searches contacts and recents; empty query shows "No Results".
struct SearchView: View {
    @EnvironmentObject private var model: PhoneModel

    @State private var query = ""
    @State private var searching = false

    private struct Result: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let number: String
    }

    var body: some View {
        NavigationStack {
            Group {
                if results.isEmpty {
                    VStack(spacing: 6) {
                        Text("No Results")
                            .font(.title3.weight(.semibold))
                        Text("Try a new search.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(results) { result in
                        Button {
                            model.call(result.number)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(result.title)
                                        .foregroundStyle(.primary)
                                    Text(result.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .searchable(text: $query, isPresented: $searching, prompt: "Search")
            .onAppear { searching = true }
        }
    }

    private var results: [Result] {
        guard !query.isEmpty else { return [] }
        var found: [Result] = []

        for contact in model.contacts where matches(contact.name, contact.number) {
            found.append(
                Result(
                    id: "c-\(contact.id)",
                    title: contact.name,
                    subtitle: contact.number,
                    number: contact.number
                )
            )
        }
        for call in model.recents where matches(call.displayName, call.number) {
            found.append(
                Result(
                    id: "r-\(call.id)",
                    title: call.displayName,
                    subtitle: call.number,
                    number: call.number
                )
            )
        }
        return found
    }

    private func matches(_ name: String, _ number: String) -> Bool {
        name.localizedCaseInsensitiveContains(query)
            || number.localizedCaseInsensitiveContains(query)
    }
}

#Preview {
    SearchView().environmentObject(PhoneModel())
}
