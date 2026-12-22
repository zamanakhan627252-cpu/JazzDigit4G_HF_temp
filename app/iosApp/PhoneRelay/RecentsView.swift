import SwiftUI
import UIKit

enum CallFilter: String, CaseIterable {
    case calls, missed, voicemail, spam

    var title: String {
        switch self {
        case .calls: "Calls"
        case .missed: "Missed"
        case .voicemail: "Voicemail"
        case .spam: "Spam"
        }
    }

    var icon: String {
        switch self {
        case .calls: "phone"
        case .missed: "phone.arrow.down.left"
        case .voicemail: "recordingtape"
        case .spam: "xmark.bin"
        }
    }
}

enum CallLayout: String {
    case classic, unified
}

/// Recents, matching the system Phone app: Edit and a filter on the top bar,
/// All/Missed in the middle, then the large title and day sections.
struct RecentsView: View {
    @EnvironmentObject private var model: PhoneModel

    @State private var missedOnly = false
    @State private var showFilter = false
    @State private var showSettings = false

    @AppStorage("callLayout") private var layoutRaw = CallLayout.unified.rawValue
    @AppStorage("callFilter") private var filterRaw = CallFilter.calls.rawValue

    private var layout: CallLayout {
        get { CallLayout(rawValue: layoutRaw) ?? .unified }
        nonmutating set { layoutRaw = newValue.rawValue }
    }

    private var filter: CallFilter {
        get { CallFilter(rawValue: filterRaw) ?? .calls }
        nonmutating set { filterRaw = newValue.rawValue }
    }

    var body: some View {
        NavigationStack {
            Group {
                if sections.isEmpty {
                    Text(emptyTitle)
                        .font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(sections) { section in
                            Section(section.title) {
                                ForEach(section.calls) { call in
                                    Button {
                                        model.call(call.number)
                                    } label: {
                                        row(call)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button {
                                            model.call(call.number)
                                        } label: {
                                            Label("Call \(call.number)", systemImage: "phone")
                                        }
                                        Button {
                                            UIPasteboard.general.string = call.number
                                        } label: {
                                            Label("Copy Number", systemImage: "doc.on.doc")
                                        }
                                        Button {
                                            model.addFavorite(RelayContact(name: call.displayName, number: call.number))
                                        } label: {
                                            Label("Add to Favourites", systemImage: "star")
                                        }
                                    }
                                }
                                .onDelete { offsets in
                                    let ids = offsets.map { section.calls[$0].id }
                                    model.recents.removeAll { ids.contains($0.id) }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Recents")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $missedOnly) {
                        Text("All").tag(false)
                        Text("Missed").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 190)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showFilter = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                    }
                    .popover(isPresented: $showFilter, arrowEdge: .top) {
                        CallsFilterMenu(
                            layout: Binding(get: { layout }, set: { layout = $0 }),
                            filter: Binding(get: { filter }, set: { filter = $0 }),
                            openSettings: { showSettings = true }
                        )
                        .presentationCompactAdaptation(.popover)
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    RelaySettingsView()
                        .environmentObject(model)
                }
            }
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .voicemail: "No Voicemail"
        case .spam: "No Spam"
        default: "No Recents"
        }
    }

    private func row(_ call: RecentCall) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(for: call))
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(call.missed ? Color.red : Color.primary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(call.displayName)
                    .foregroundStyle(call.missed ? Color.red : Color.primary)
                Text(call.number)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(Self.timeText(call.date))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    private func icon(for call: RecentCall) -> String {
        if call.missed { return "phone.down.fill" }
        return call.incoming ? "phone.arrow.down.left" : "phone.arrow.up.right"
    }

    private struct DaySection: Identifiable {
        let title: String
        let calls: [RecentCall]
        var id: String { title }
    }

    private var sections: [DaySection] {
        var filtered = model.recents
        switch filter {
        case .calls: break
        case .missed: filtered = filtered.filter { $0.missed }
        case .voicemail, .spam: filtered = []
        }
        if missedOnly { filtered = filtered.filter { $0.missed } }

        let calendar = Calendar.current
        let today = filtered.filter { calendar.isDateInToday($0.date) }
        let yesterday = filtered.filter { calendar.isDateInYesterday($0.date) }
        let earlier = filtered.filter {
            !calendar.isDateInToday($0.date) && !calendar.isDateInYesterday($0.date)
        }

        var result: [DaySection] = []
        if !today.isEmpty { result.append(DaySection(title: "Today", calls: today)) }
        if !yesterday.isEmpty { result.append(DaySection(title: "Yesterday", calls: yesterday)) }
        if !earlier.isEmpty { result.append(DaySection(title: "Earlier", calls: earlier)) }
        return result
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE"
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()

    private static func timeText(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return timeFormatter.string(from: date) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return weekdayFormatter.string(from: date)
        }
        return dateFormatter.string(from: date)
    }
}

/// The popover behind the three-bars button, matching the system menu: the
/// Classic/Unified layout choice, the call filters, and "Manage Filtering".
struct CallsFilterMenu: View {
    @Binding var layout: CallLayout
    @Binding var filter: CallFilter
    var openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 26) {
                layoutOption(.classic, title: "Classic")
                layoutOption(.unified, title: "Unified")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            Divider()
                .padding(.vertical, 10)

            VStack(spacing: 0) {
                ForEach(visibleFilters, id: \.self) { value in
                    Button {
                        filter = value
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .semibold))
                                .opacity(filter == value ? 1 : 0)
                                .frame(width: 14)
                            Image(systemName: value.icon)
                                .font(.system(size: 18, weight: .regular))
                                .frame(width: 22)
                            Text(value.title)
                                .font(.system(size: 17))
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()
                .padding(.vertical, 10)

            Button {
                dismiss()
            } label: {
                Text("Manage Filtering")
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)

            Divider()
                .padding(.vertical, 8)

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    openSettings()
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17))
                    Text("Settings")
                        .font(.system(size: 16))
                    Spacer()
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 14)
        }
        .frame(width: 236)
    }

    private var visibleFilters: [CallFilter] {
        layout == .classic
            ? [.calls, .spam]
            : [.calls, .missed, .voicemail, .spam]
    }

    private func layoutOption(_ value: CallLayout, title: String) -> some View {
        let selected = layout == value
        return VStack(spacing: 7) {
            PhoneTile(classic: value == .classic)

            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(.primary)

            ZStack {
                Circle()
                    .stroke(Color.gray.opacity(0.45), lineWidth: 1.2)
                    .frame(width: 20, height: 20)
                if selected {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 20, height: 20)
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            layout = value
            dismiss()
        }
    }
}

#Preview {
    RecentsView().environmentObject(PhoneModel())
}

/// Mini phone for the Classic/Unified choice, drawn like the system artwork:
/// a filled body, a white screen and the home button underneath.
struct PhoneTile: View {
    let classic: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(classic ? Color(white: 0.62) : Color.blue)
                .frame(width: 48, height: 84)

            screen
                .offset(y: -7)

            Circle()
                .stroke(Color.white, lineWidth: 1.1)
                .frame(width: 8, height: 8)
                .offset(y: 36)
        }
        .frame(width: 48, height: 84)
    }

    private var screen: some View {
        VStack(spacing: 3) {
            if classic {
                ForEach(0..<5, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color(white: 0.87))
                        .frame(height: 4)
                }
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(white: 0.45))
                    .frame(height: 5)
            } else {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(8), spacing: 3), count: 3),
                    spacing: 3
                ) {
                    ForEach(0..<9, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.blue.opacity(0.55))
                            .frame(width: 8, height: 8)
                    }
                }
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.blue)
                    .frame(height: 5)
            }
        }
        .padding(5)
        .frame(width: 40, height: 58)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 2.5))
    }
}