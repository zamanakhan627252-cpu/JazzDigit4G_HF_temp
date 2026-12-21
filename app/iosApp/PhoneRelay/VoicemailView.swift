import SwiftUI

/// Voicemail, matching the system Phone app's empty state.
struct VoicemailView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("No Voicemail", systemImage: "recordingtape")
            } description: {
                Text("Voicemail from callers will appear here.")
            }
            .navigationTitle("Voicemail")
        }
    }
}

#Preview {
    VoicemailView()
}
