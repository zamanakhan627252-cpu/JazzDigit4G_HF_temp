import Foundation
import UIKit

/// Account access for PhoneRelay.
///
/// The phone keeps a device token from activation and calls a handful of
/// security-definer RPCs; none of the tables are reachable directly. The
/// server decides whether the account may relay and this mirrors the answer.
final class RelayAccess: ObservableObject {
    struct Snapshot {
        var registered = false
        var allowed = false
        var plan = ""
        var status = ""
        var expiresAt: String?
        var trialAllowed: Int?
        var trialUsed = 0
        var moduleKeyId: String?
        var moduleFingerprint: String?
        var overlap = false
        var blockedReason: String?
        var reason = ""
    }

    static let shared = RelayAccess()

    @Published private(set) var snapshot = Snapshot()

    private let tokenKey = "relayDeviceToken"
    private let snapshotKey = "relaySnapshot"

    private init() {
        if let raw = UserDefaults.standard.string(forKey: snapshotKey),
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            snapshot = Self.parse(json)
        }
    }

    var token: String? {
        if let value = KeychainStore.string(tokenKey) { return value }
        if let legacy = UserDefaults.standard.string(forKey: tokenKey) {
            KeychainStore.set(legacy, for: tokenKey)
            UserDefaults.standard.removeObject(forKey: tokenKey)
            return legacy
        }
        return nil
    }
    var isAllowed: Bool { snapshot.allowed }

    var deviceId: String {
        UIDevice.current.identifierForVendor?.uuidString ?? "unknown"
    }

    var fingerprint: String {
        (UIDevice.current.model + "|" + UIDevice.current.systemName + UIDevice.current.systemVersion)
            .replacingOccurrences(of: " ", with: "_")
    }

    // MARK: - RPCs

    func activate(code: String) async -> String? {
        do {
            let reply = try await rpc("pr_activate", [
                "p_code": code.trimmingCharacters(in: .whitespacesAndNewlines),
                "p_device_id": deviceId,
                "p_platform": "ios",
                "p_fingerprint": fingerprint,
            ])
            guard reply["ok"] as? Bool == true, let token = reply["token"] as? String else {
                return "Code not accepted (\(reply["reason"] as? String ?? "unknown"))"
            }
            KeychainStore.set(token, for: tokenKey)
            UserDefaults.standard.removeObject(forKey: tokenKey)
            store(reply)
            return nil
        } catch {
            return "Could not reach the server: \(error.localizedDescription)"
        }
    }

    /// Stores this phone's VoIP push token with the account (incoming-call ring).
    func registerPushToken(_ pushToken: String?) async {
        guard let token else { return }
        _ = try? await rpc("pr_push_token", [
            "p_token": token,
            "p_push_token": pushToken ?? "",
            "p_env": "production",
        ])
    }

    /// Stores the regular APNs token used for silent BLE-reconnect wakes.
    func registerWakeToken(_ wakeToken: String) async {
        guard let token else { return }
        _ = try? await rpc("pr_wake_token", [
            "p_token": token,
            "p_wake_token": wakeToken,
            "p_env": "production",
        ])
    }

    /// iOS path: sign in with Apple, then bind this phone to the account.
    func login() async -> String? {
        guard RelayConfig.isConfigured else {
            return "Set SupabaseURL and SupabaseAnonKey in Info.plist first."
        }
        guard let access = await GoogleAuth.shared.token() else {
            return "Sign in first"
        }
        do {
            let reply = try await rpc("pr_login", [
                "p_device_id": deviceId,
                "p_platform": "ios",
                "p_fingerprint": fingerprint,
            ], bearer: access)
            guard reply["ok"] as? Bool == true, let token = reply["token"] as? String else {
                // The database says this account may not relay (or this device
                // is blocked): drop any cached authorization so the relay link
                // is torn down instead of continuing on an old grant.
                forget()
                if (reply["reason"] as? String) == "no_subscription" {
                    return "This account isn't set up for relay."
                }
                return "Not signed in"
            }
            KeychainStore.set(token, for: tokenKey)
            UserDefaults.standard.removeObject(forKey: tokenKey)
            store(reply)
            await ensureLanToken()
            return nil
        } catch {
            return "Could not reach the server: \(error.localizedDescription)"
        }
    }

    /// Fetches the LAN pairing token from the account when it is not on this
    /// phone yet (reinstall, new iPhone). Stored in the Keychain, so the app
    /// reconnects without the customer typing anything.
    func ensureLanToken() async {
        if let existing = KeychainStore.string("lanPairingToken"), !existing.isEmpty { return }
        guard let device = token else { return }
        guard let reply = try? await rpc("pr_lan_token", ["p_token": device]) else { return }
        if let value = reply["token"] as? String, !value.isEmpty {
            KeychainStore.set(value, for: "lanPairingToken")
            UserDefaults.standard.removeObject(forKey: "lanPairingToken")
        }
    }

    /// Deletes the signed-in account and its relay data on the server.
    func deleteAccount() async -> String? {
        guard let access = await GoogleAuth.shared.token() else {
            return "Sign in first"
        }
        do {
            let reply = try await rpc("pr_delete_account", [:], bearer: access)
            guard reply["ok"] as? Bool == true else {
                return "The server did not delete the account"
            }
            forget()
            return nil
        } catch {
            return "Could not reach the server: \(error.localizedDescription)"
        }
    }
    func heartbeat(moduleKeyId: String? = nil, moduleFp: String? = nil) async {
        guard let token else { return }
        var body: [String: Any] = ["p_token": token, "p_fingerprint": fingerprint]
        if let moduleKeyId { body["p_module_key_id"] = moduleKeyId }
        if let moduleFp { body["p_module_fp"] = moduleFp }
        if let reply = try? await rpc("pr_heartbeat", body) {
            store(reply)
        }
    }

    func takeOver() async {
        guard let token else { return }
        if let reply = try? await rpc("pr_take_over", ["p_token": token]) {
            store(reply)
        }
    }

    /// Why the last call was refused, for the in-app log.
    private(set) var lastCallReason: String?

    /// Ask whether this call may relay. Offline answers true: the network must
    /// not block a call.
    func consume(callId: String) async -> Bool {
        guard let token else {
            lastCallReason = "no_token"
            return false
        }
        let formatter = ISO8601DateFormatter()
        let body: [String: Any] = [
            "p_token": token,
            "p_call_id": callId,
            "p_started_at": formatter.string(from: Date()),
        ]
        guard let reply = try? await rpc("pr_consume_call", body) else {
            // The relay is local: a status check that cannot reach the server
            // must never hang up a live call. The call is simply not counted.
            lastCallReason = "offline"
            return true
        }
        store(reply)
        lastCallReason = reply["reason"] as? String
        return reply["ok"] as? Bool ?? false
    }

    func reportFlag(_ kind: String, detail: String? = nil) {
        guard let token else { return }
        Task {
            _ = try? await rpc("pr_report_flag", [
                "p_token": token,
                "p_kind": kind,
                "p_detail": detail ?? "",
            ])
        }
    }

    func uploadDiagnostics(_ payload: [String: Any]) {
        guard let token else { return }
        Task {
            _ = try? await rpc("pr_diag", ["p_token": token, "p_payload": payload])
        }
    }

    func forget() {
        KeychainStore.set(nil, for: tokenKey)
        UserDefaults.standard.removeObject(forKey: tokenKey)
        KeychainStore.set(nil, for: "lanPairingToken")
        UserDefaults.standard.removeObject(forKey: "lanPairingToken")
        UserDefaults.standard.removeObject(forKey: snapshotKey)
        snapshot = Snapshot()
    }

    // MARK: - Plumbing

    private func rpc(_ name: String, _ body: [String: Any], bearer: String? = nil) async throws -> [String: Any] {
        guard let url = URL(string: RelayConfig.supabaseURL + "/rest/v1/rpc/" + name) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.addValue(RelayConfig.anonKey, forHTTPHeaderField: "apikey")
        if let bearer { request.addValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let text = String(decoding: data, as: UTF8.self)
            throw NSError(domain: "RelayAccess", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: text])
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func store(_ json: [String: Any]) {
        let parsed = Self.parse(json)
        DispatchQueue.main.async { self.snapshot = parsed }
        if let data = try? JSONSerialization.data(withJSONObject: json),
           let text = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(text, forKey: snapshotKey)
        }
    }

    private static func parse(_ json: [String: Any]) -> Snapshot {
        var s = Snapshot()
        s.registered = json["registered"] as? Bool ?? false
        s.allowed = json["allowed"] as? Bool ?? false
        s.plan = json["plan"] as? String ?? ""
        s.status = json["status"] as? String ?? ""
        s.expiresAt = json["expires_at"] as? String
        s.trialAllowed = json["trial_allowed"] as? Int
        s.trialUsed = json["trial_used"] as? Int ?? 0
        s.moduleKeyId = json["module_key_id"] as? String
        s.moduleFingerprint = json["module_fingerprint"] as? String
        s.overlap = json["overlap"] as? Bool ?? false
        s.blockedReason = json["blocked_reason"] as? String
        s.reason = json["reason"] as? String ?? ""
        return s
    }

    /// The Settings line, same style as PhoneLink.
    /// The Settings status line. No plan names or trial counters are shown.
    func planLine() -> String {
        let s = snapshot
        if !s.registered { return "Not enabled" }
        if s.status == "blocked" {
            return "Blocked" + (s.blockedReason.map { " - \($0)" } ?? "")
        }
        if !s.allowed {
            if trialExhausted { return "Trial used up - purchase a plan" }
            if s.plan.isEmpty { return "Not enabled" }
            return "Not enabled - purchase a plan"
        }
        return "Enabled"
    }

    /// True when the free trial has spent all of its calls.
    var trialExhausted: Bool {
        snapshot.plan == "trial" && !snapshot.allowed
    }

    /// Re-reads the account so a newly granted plan is picked up without a
    /// relaunch. Uses the device token when there is one (activation), else the
    /// Apple session.
    @discardableResult
    func refreshAccess() async -> String? {
        if token != nil {
            await heartbeat()
            return nil
        }
        return await login()
    }
}
