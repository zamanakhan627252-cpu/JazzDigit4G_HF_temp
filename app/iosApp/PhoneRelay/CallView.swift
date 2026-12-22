import SwiftUI

struct CallView: View {
    @EnvironmentObject private var model: PhoneModel
    @State private var showDTMF = false
    @State private var incomingArmed = false

    var body: some View {
        GeometryReader { geo in
            callContent(in: geo.size)
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $showDTMF) {
            DTMFView().environmentObject(model)
                .presentationDetents([.medium])
        }
    }

    @ViewBuilder
    private func callContent(in size: CGSize) -> some View {
        let w = size.width
        let h = size.height
        let actionSize = max(54, min(74, min(w * 0.185, h * 0.105)))
        let endSize = max(58, min(86, min(w * 0.22, h * 0.12)))
        let gridSpacing = max(8, min(22, min(w * 0.055, h * 0.028)))
        let gridPad = max(14, min(36, w * 0.09))
        let nameFont = min(38, max(26, w * 0.1))
        let topGap = max(12, min(28, h * 0.04))
        let bottomGap = max(12, min(28, h * 0.04))

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.10, green: 0.13, blue: 0.18),
                    Color(red: 0.03, green: 0.04, blue: 0.06),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 10) {
                Spacer(minLength: topGap)

                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))

                if let started = model.callStartedAt, model.callState.isActive {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(Self.duration(since: started, now: context.date))
                            .font(.system(size: min(17, max(14, h * 0.022)), weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }

                Text(displayName)
                    .font(.system(size: nameFont, weight: .regular))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
                    .padding(.horizontal, 24)

                if let number = model.callState.number, number != displayName {
                    Text(number)
                        .font(.system(size: min(16, max(13, h * 0.022))))
                        .foregroundStyle(.white.opacity(0.6))
                }

                Spacer()

                if case .incoming = model.callState {
                    HStack(spacing: min(72, max(36, w * 0.19))) {
                        CallCircleButton(icon: "phone.down.fill", label: "Decline", color: .red, size: endSize) {
                            model.decline(from: "button")
                        }
                        CallCircleButton(icon: "phone.fill", label: "Accept", color: .green, size: endSize) {
                            model.accept()
                        }
                    }
                    .disabled(!incomingArmed)
                    .opacity(incomingArmed ? 1 : 0.55)
                    // The screen appears under the finger that just opened the
                    // app / tapped the notification; ignore that first touch.
                    .task(id: model.callState.number) {
                        incomingArmed = false
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        incomingArmed = true
                    }
                } else {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: gridSpacing), count: 3),
                        spacing: gridSpacing
                    ) {
                        CallAction(
                            icon: model.isMuted ? "mic.slash.fill" : "mic.fill",
                            label: "mute",
                            active: model.isMuted,
                            size: actionSize
                        ) { model.toggleMute() }

                        CallAction(icon: "circle.grid.3x3.fill", label: "keypad", active: false, size: actionSize) {
                            showDTMF = true
                        }
                        CallAction(
                            icon: model.isSpeaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                            label: "audio",
                            active: model.isSpeaker,
                            size: actionSize
                        ) { model.toggleSpeaker() }

                        CallAction(icon: "person.badge.plus", label: "add call", active: false, size: actionSize) {}
                        CallAction(icon: "video.fill", label: "FaceTime", active: false, size: actionSize) {}
                        CallAction(icon: "person.crop.circle", label: "contacts", active: false, size: actionSize) {}
                    }
                    .padding(.horizontal, gridPad)

                    Spacer(minLength: bottomGap)

                    CallCircleButton(icon: "phone.down.fill", label: "end", color: .red, size: endSize) {
                        model.end()
                    }
                }

                Spacer(minLength: bottomGap)
            }
            .padding(.horizontal, max(14, min(20, w * 0.05)))
        }
    }

    private var displayName: String {
        let digits = (model.callState.number ?? "").filter(\.isNumber)
        if !digits.isEmpty,
           let contact = model.contacts.first(where: { $0.number.filter(\.isNumber) == digits }) {
            return contact.name
        }
        return model.callState.number ?? ""
    }

    private var statusText: String {
        switch model.callState {
        case .incoming: "Incoming call"
        case .outgoing: "Calling\u{2026}"
        case .active: "Connected"
        case .idle: ""
        }
    }

    private static func duration(since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct DTMFView: View {
    @EnvironmentObject private var model: PhoneModel
    @Environment(\.dismiss) private var dismiss

    private let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]

    var body: some View {
        NavigationStack {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3),
                spacing: 14
            ) {
                ForEach(keys, id: \.self) { key in
                    Button {
                        if let digit = key.first { model.sendDTMF(digit) }
                    } label: {
                        Text(key)
                            .font(.system(size: 28, weight: .regular))
                            .frame(maxWidth: .infinity)
                            .frame(height: 58)
                            .background(Color(.secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(20)
            .navigationTitle("Keypad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct CallAction: View {
    let icon: String
    let label: String
    let active: Bool
    var size: CGFloat = 68
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: size * 0.1) {
                Image(systemName: icon)
                    .font(.system(size: size * 0.35, weight: .regular))
                    .frame(width: size, height: size)
                    .background(active ? Color.white : Color.white.opacity(0.16))
                    .foregroundStyle(active ? Color.black : Color.white)
                    .clipShape(Circle())
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .buttonStyle(.plain)
    }
}

struct CallCircleButton: View {
    let icon: String
    let label: String
    let color: Color
    var size: CGFloat = 78
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: size * 0.1) {
                Image(systemName: icon)
                    .font(.system(size: size * 0.385, weight: .semibold))
                    .frame(width: size, height: size)
                    .foregroundStyle(.white)
                    .background(color)
                    .clipShape(Circle())
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    CallView().environmentObject(PhoneModel())
}
