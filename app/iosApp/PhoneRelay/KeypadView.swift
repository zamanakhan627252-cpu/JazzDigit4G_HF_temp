import SwiftUI

/// Keypad, matching the system Phone app: number at the top, large round keys,
/// green call button with the clear capsule beside it. The grid is anchored —
/// a contact suggestion never moves it.
struct KeypadView: View {
    @EnvironmentObject private var model: PhoneModel

    private enum Sheet: String, Identifiable {
        case settings, contact
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var deleteTimer: Timer?
    @State private var holdWork: DispatchWorkItem?

    private struct Key: Identifiable {
        let id: String
        let letters: String
    }

    private let keys: [Key] = [
        Key(id: "1", letters: ""), Key(id: "2", letters: "ABC"), Key(id: "3", letters: "DEF"),
        Key(id: "4", letters: "GHI"), Key(id: "5", letters: "JKL"), Key(id: "6", letters: "MNO"),
        Key(id: "7", letters: "PQRS"), Key(id: "8", letters: "TUV"), Key(id: "9", letters: "WXYZ"),
        Key(id: "*", letters: ""), Key(id: "0", letters: "+"), Key(id: "#", letters: ""),
    ]

    private var simLabel: String {
        if let sub = model.selectedLanSubId,
           let sim = model.lan.sims.first(where: { $0.subId == sub }) {
            return sim.label
        }
        return model.lan.sims.first?.label ?? "SIM"
    }

    /// First contact matching the typed digits, either in the number or in the
    /// name's T9 letters (2228 → "ABBU").
    private var matchingContact: RelayContact? {
        let digits = model.number.filter(\.isNumber)
        guard !digits.isEmpty else { return nil }
        return model.contacts.first { contact in
            let number = contact.number.filter(\.isNumber)
            return number.contains(digits) || Self.t9(contact.name).hasPrefix(digits)
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                keypadContent(in: geo.size)
            }
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $sheet) { which in
                switch which {
                case .settings:
                    NavigationStack {
                        RelaySettingsView()
                            .environmentObject(model)
                    }
                case .contact:
                    NewContactView(initialNumber: model.number)
                        .environmentObject(model)
                }
            }
            .animation(.easeInOut(duration: 0.12), value: model.number.isEmpty)
            .onChange(of: model.lan.sims) { _, sims in
                if model.selectedLanSubId == nil, let first = sims.first {
                    model.selectedLanSubId = first.subId
                }
            }
            .onChange(of: model.lan.connected) { _, on in
                if on, model.selectedLanSubId == nil, let first = model.lan.sims.first {
                    model.selectedLanSubId = first.subId
                }
            }
        }
    }

    @ViewBuilder
    private func keypadContent(in size: CGSize) -> some View {
        let w = size.width
        let h = size.height
        let hPad = max(14, min(30, w * 0.06))
        let gridSpacingX = max(10, min(28, w * 0.055))
        let gridSpacingY = max(6, min(14, h * 0.014))
        let numberH = max(42, min(52, h * 0.088))
        let pillH = max(36, min(46, h * 0.078))
        let gapTop = max(8, min(24, h * 0.036))
        let gapBottom = max(4, min(8, h * 0.011))
        let callSize = max(50, min(70, min(w * 0.19, h * 0.11)))
        let simReserve: CGFloat = model.lan.connected ? 26 : 0
        let reserved = 30 + numberH + pillH + gapTop + gapBottom + callSize + simReserve
        let keyByWidth = (w - 2 * hPad - 2 * gridSpacingX) / 3
        let keyByHeight = (h - reserved - 3 * gridSpacingY) / 4
        let keySize = max(42, min(84, min(keyByWidth, keyByHeight)))
        let clearW = max(40, min(52, callSize * 0.76))
        let clearH = max(26, min(32, callSize * 0.47))
        let clearPad = max(20, min(52, w * 0.14))

        VStack(spacing: 0) {
            HStack {
                Spacer()
                if !model.number.isEmpty {
                    Button {
                        sheet = .contact
                    } label: {
                        Image(systemName: "person.crop.circle.badge.plus")
                            .font(.system(size: min(23, max(19, w * 0.058)), weight: .regular))
                            .foregroundStyle(.primary)
                    }
                }
            }
            .frame(height: 30)
            .padding(.horizontal, hPad)
            .padding(.top, 2)

            Text(model.number.isEmpty ? " " : model.number)
                .font(.system(size: min(42, max(32, w * 0.11)), weight: .light))
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .frame(height: numberH)

            // Fixed slot: the suggestion never pushes the keypad down.
            ZStack {
                if let match = matchingContact {
                    Button {
                        model.number = match.number
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "person.crop.circle.fill")
                                .foregroundStyle(.secondary)
                            Text(pillName(match, digits: matchDigits))
                            Text(pillNumber(match, digits: matchDigits))
                        }
                        .font(.system(size: min(20, max(16, w * 0.05))))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
            }
            .frame(height: pillH)
            .padding(.horizontal, max(14, hPad * 0.75))

            Spacer().frame(height: gapTop)

            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(keySize), spacing: gridSpacingX), count: 3),
                alignment: .center,
                spacing: gridSpacingY
            ) {
                ForEach(keys) { key in
                    let plus: (() -> Void)? = key.id == "0"
                        ? { model.append("+") }
                        : nil
                    KeypadButton(
                        digit: key.id,
                        letters: key.letters,
                        size: keySize,
                        onLongPress: plus
                    ) {
                        model.append(key.id)
                    }
                }
            }
            .frame(maxWidth: .infinity)

            Spacer().frame(height: gapBottom)

            ZStack {
                Button {
                    model.placeCall()
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: callSize * 0.4, weight: .semibold))
                        .frame(width: callSize, height: callSize)
                        .foregroundStyle(.white)
                        .background(Color.green)
                        .clipShape(Circle())
                }
                .disabled(model.number.trimmingCharacters(in: .whitespaces).isEmpty)
                .opacity(model.number.trimmingCharacters(in: .whitespaces).isEmpty ? 0.35 : 1)

                HStack {
                    Spacer()
                    if !model.number.isEmpty {
                        Image(systemName: "xmark")
                            .font(.system(size: min(16, max(12, clearH * 0.5)), weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: clearW, height: clearH)
                            .background(Color(.systemGray5), in: ClearTagShape())
                            .contentShape(ClearTagShape())
                            .onTapGesture {
                                model.backspace()
                            }
                            .onLongPressGesture(minimumDuration: 0.28, maximumDistance: 30, pressing: { pressing in
                                if pressing {
                                    beginClearPress()
                                } else {
                                    endClearPress()
                                }
                            }, perform: {})
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, clearPad)
            }

            Spacer(minLength: 0)

            if model.lan.connected {
                simMenu
                    .padding(.bottom, 6)
            }
        }
    }

    /// Long-press on the clear key: wait 0.28 s, then delete one digit every
    /// 0.12 s until released.
    private func beginClearPress() {
        endClearPress()
        let work = DispatchWorkItem { startRepeatingDelete() }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func endClearPress() {
        holdWork?.cancel()
        holdWork = nil
        stopRepeatingDelete()
    }

    private func startRepeatingDelete() {
        stopRepeatingDelete()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { timer in
            DispatchQueue.main.async {
                if model.number.isEmpty {
                    timer.invalidate()
                } else {
                    model.backspace()
                }
            }
        }
        deleteTimer = timer
    }

    private func stopRepeatingDelete() {
        deleteTimer?.invalidate()
        deleteTimer = nil
    }

    private var simMenu: some View {
        Menu {
            ForEach(model.lan.sims) { sim in
                Button {
                    model.selectedLanSubId = sim.subId
                } label: {
                    if model.selectedLanSubId == sim.subId {
                        Label(sim.label, systemImage: "checkmark")
                    } else {
                        Label(sim.label, systemImage: "wifi")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "wifi")
                Text(simLabel)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.tertiary)
        }
    }

    private var matchDigits: String {
        model.number.filter(\.isNumber)
    }

    /// Only the letters the typed digits spell are black ("22" -> "Ab" in
    /// "Abbu G"); the rest of the name stays grey.
    private func pillName(_ contact: RelayContact, digits: String) -> AttributedString {
        guard !digits.isEmpty, Self.t9(contact.name).hasPrefix(digits) else {
            var grey = AttributedString(contact.name)
            grey.foregroundColor = .secondary
            return grey
        }

        var remaining = digits
        var consumed = 0
        for character in contact.name {
            if remaining.isEmpty { break }
            if let digit = Self.t9Digit(character) {
                if digit == remaining.first {
                    remaining.removeFirst()
                    consumed += 1
                } else {
                    break
                }
            } else {
                consumed += 1
            }
        }

        let split = contact.name.index(contact.name.startIndex, offsetBy: consumed)
        var head = AttributedString(String(contact.name[..<split]))
        head.foregroundColor = .primary
        var tail = AttributedString(String(contact.name[split...]))
        tail.foregroundColor = .secondary

        var result = AttributedString()
        result.append(head)
        result.append(tail)
        return result
    }

    /// When the match is numeric, the matching digits are black and the rest
    /// grey, as in the system keypad.
    private func pillNumber(_ contact: RelayContact, digits: String) -> AttributedString {
        if Self.t9(contact.name).hasPrefix(digits) {
            var text = AttributedString(contact.number)
            text.foregroundColor = .secondary
            return text
        }
        return Self.highlightedNumber(contact.number, digits: digits)
    }

    private static func highlightedNumber(_ number: String, digits: String) -> AttributedString {
        let plain = number.filter(\.isNumber)
        guard !digits.isEmpty, let range = plain.range(of: digits) else {
            var text = AttributedString(number)
            text.foregroundColor = .secondary
            return text
        }

        let startDigit = plain.distance(from: plain.startIndex, to: range.lowerBound)
        let endDigit = startDigit + digits.count

        var digitIndex = 0
        var index = number.startIndex
        var startChar: String.Index?
        var endChar: String.Index?
        while index < number.endIndex {
            let character = number[index]
            if character.isNumber {
                if digitIndex == startDigit, startChar == nil { startChar = index }
                if digitIndex == endDigit { endChar = index; break }
                digitIndex += 1
            }
            index = number.index(after: index)
        }

        guard let start = startChar else {
            var text = AttributedString(number)
            text.foregroundColor = .secondary
            return text
        }
        let end = endChar ?? number.endIndex

        var result = AttributedString()
        var head = AttributedString(String(number[number.startIndex..<start]))
        head.foregroundColor = .secondary
        var middle = AttributedString(String(number[start..<end]))
        middle.foregroundColor = .primary
        var tail = AttributedString(String(number[end...]))
        tail.foregroundColor = .secondary
        result.append(head)
        result.append(middle)
        result.append(tail)
        return result
    }

    private static func t9Digit(_ character: Character) -> Character? {
        guard let upper = character.uppercased().first else { return nil }
        switch upper {
        case "A"..."C": return "2"
        case "D"..."F": return "3"
        case "G"..."I": return "4"
        case "J"..."L": return "5"
        case "M"..."O": return "6"
        case "P"..."S": return "7"
        case "T"..."V": return "8"
        case "W"..."Z": return "9"
        default: return nil
        }
    }

    private static func t9(_ name: String) -> String {
        let map: [Character: Character] = [
            "A": "2", "B": "2", "C": "2",
            "D": "3", "E": "3", "F": "3",
            "G": "4", "H": "4", "I": "4",
            "J": "5", "K": "5", "L": "5",
            "M": "6", "N": "6", "O": "6",
            "P": "7", "Q": "7", "R": "7", "S": "7",
            "T": "8", "U": "8", "V": "8",
            "W": "9", "X": "9", "Y": "9", "Z": "9",
        ]
        return String(name.uppercased().compactMap { map[$0] })
    }
}

/// The clear key: a rounded rectangle with a pointed left edge, like the
/// system keypad's delete key.
struct ClearTagShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius: CGFloat = 9
        let tip: CGFloat = 12
        let width = rect.width
        let height = rect.height

        path.move(to: CGPoint(x: tip, y: 0))
        path.addLine(to: CGPoint(x: width - radius, y: 0))
        path.addQuadCurve(to: CGPoint(x: width, y: radius), control: CGPoint(x: width, y: 0))
        path.addLine(to: CGPoint(x: width, y: height - radius))
        path.addQuadCurve(to: CGPoint(x: width - radius, y: height), control: CGPoint(x: width, y: height))
        path.addLine(to: CGPoint(x: tip, y: height))
        path.addLine(to: CGPoint(x: 0, y: height / 2))
        path.closeSubpath()
        return path
    }
}

struct KeypadButton: View {
    let digit: String
    let letters: String
    var size: CGFloat = 68
    var onLongPress: (() -> Void)? = nil
    let action: () -> Void

    var body: some View {
        if let longPress = onLongPress {
            tile
                .contentShape(Circle())
                .gesture(
                    ExclusiveGesture(
                        LongPressGesture(minimumDuration: 0.4).onEnded { _ in longPress() },
                        TapGesture().onEnded { action() }
                    )
                )
        } else {
            Button(action: action) { tile }
                .buttonStyle(.plain)
        }
    }

    private var tile: some View {
        VStack(spacing: size * 0.044) {
            Text(digit)
                .font(.system(size: size * 0.485, weight: .regular))
                .foregroundStyle(.primary)
                .offset(y: digit == "*" ? size * 0.06 : 0)
            if !letters.isEmpty {
                Text(letters)
                    .font(.system(size: size * 0.14, weight: .semibold))
                    .tracking(size * 0.026)
                    .foregroundStyle(.primary)
            }
        }
        .frame(width: size, height: size)
        .background(Color(.systemBackground), in: Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.09)))
        .shadow(color: .black.opacity(0.045), radius: 3, y: 1)
    }
}
#Preview {
    KeypadView().environmentObject(PhoneModel())
}
