import Foundation

/// Supabase configuration for the PhoneRelay project.
///
/// Filled from Info.plist so the URL and the publishable (anon) key are not
/// baked into Swift source. Only public values belong here; the service key
/// never ships in the app.
enum RelayConfig {
    static var supabaseURL: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "SupabaseURL") as? String ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static var anonKey: String {
        (Bundle.main.object(forInfoDictionaryKey: "SupabaseAnonKey") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var isConfigured: Bool {
        !supabaseURL.isEmpty && !anonKey.isEmpty
    }
}
