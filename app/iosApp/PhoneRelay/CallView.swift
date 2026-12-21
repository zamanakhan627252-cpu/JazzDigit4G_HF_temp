import SwiftUI

struct CallView: View {
    @EnvironmentObject private var model: PhoneModel
    @State private var showDTMF = false
    @State private var incomingArmed = false

    var body: some View {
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
                Spacer(minLength: 28)

                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))

                if let started = model.callStartedAt, model.callState.isActive {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(Self.duration(since: started, now: context.date))
                            .font(.system(size: 17, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }

                Text(displayName)
                    .font(.system(size: 38, weight: .regular))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
                    .padding(.horizontal, 24)

                if let number = model.callState.number, number != displayName {
                    Text(number)
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.6))
                }

                Spacer()

                if case .incoming = model.callState {
                    HStack(spacing: 72) {
                        CallCircleButton(icon: "phone.down.fill", label: "Decline", color: .red) {
                            model.decline(from: "button")
                        }
                        CallCircleButton(icon: "phone.fill", label: "Accept", color: .green) {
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
                        columns: Array(repeating: GridItem(.flexible(), spacing: 22), count: 3),
                        spacing: 22
                    ) {
                        CallAction(
                            icon: model.isMuted ? "mic.slash.fill" : "mic.fill",
                            label: "mute",
                            active: model.isMuted
                        ) { model.toggleMute() }

                        CallAction(icon: "circle.grid.3x3.fill", label: "keypad", active: false) {
                            showDTMF = true
                        }
                        CallAction(
                            icon: model.isSpeaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                            label: "audio",
                            active: model.isSpeaker
                        ) { model.toggleSpeaker() }

                        CallAction(icon: "person.badge.plus", label: "add call", active: false) {}
                        CallAction(icon: "video.fill", label: "FaceTime", active: false) {}
                        CallAction(icon: "person.crop.circle", label: "contacts", active: false) {}
                    }
                    .padding(.horizontal, 36)

                    Spacer(minLength: 32)

                    CallCircleButton(icon: "phone.down.fill", label: "end", color: .red) {
                        model.end()
                    }
                }

                Spacer(minLength: 28)
            }
            .padding(.horizontal, 20)
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $showDTMF) {
            DTMFView().environmentObject(model)
                .presentationDetents([.medium])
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
        case .outgoing: "Calling…"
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
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .regular))
                    .frame(width: 68, height: 68)
                    .background(active ? Color.white : Color.white.opacity(0.16))
                    .foregroundStyle(active ? Color.black : Color.white)
                    .clipShape(Circle())
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .buttonStyle(.plain)
    }
}

struct CallCircleButton: View {
    let icon: String
    let label: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .semibold))
                    .frame(width: 78, height: 78)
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
