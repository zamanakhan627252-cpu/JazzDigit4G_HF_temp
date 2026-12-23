import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

/// Sign-in through Supabase (PKCE), no third-party SDK.
///
/// On iOS the only provider is **Sign in with Apple**. The Android build uses
/// Google; neither build offers the other platform's provider.
///
/// The customer signs in once per phone; the Supabase access token is then used
/// to bind the device to their account (`pr_login`). The refresh token is kept
/// so the session survives restarts.
@MainActor
final class GoogleAuth: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = GoogleAuth()

    @Published private(set) var email: String?
    @Published private(set) var busy = false
    @Published var lastError: String?

    private static let callbackScheme = "phonerelay"
    private static let callbackURL = "phonerelay://auth-callback"

    private var accessToken: String?
    private var refreshToken: String?
    private var expiresAt: Date?
    private var session: ASWebAuthenticationSession?
    private var appleContinuation:
        CheckedContinuation<ASAuthorizationAppleIDCredential, Error>?

    private let defaults = UserDefaults.standard
    private let accessKey = "relayAccessToken"
    private let refreshKey = "relayRefreshToken"
    private let expiresKey = "relayTokenExpiry"
    private let emailKey = "relayEmail"

    override init() {
        super.init()
        // Credentials live in the Keychain (see KeychainStore). Read the plist
        // only to migrate builds that predate this, then remove it there.
        accessToken = KeychainStore.string(accessKey) ?? defaults.string(forKey: accessKey)
        refreshToken = KeychainStore.string(refreshKey) ?? defaults.string(forKey: refreshKey)
        email = KeychainStore.string(emailKey) ?? defaults.string(forKey: emailKey)
        if let raw = KeychainStore.string(expiresKey) ?? defaults.string(forKey: expiresKey),
           let seconds = Double(raw) {
            expiresAt = Date(timeIntervalSince1970: seconds)
        }
        if let value = accessToken { KeychainStore.set(value, for: accessKey) }
        if let value = refreshToken { KeychainStore.set(value, for: refreshKey) }
        if let value = email { KeychainStore.set(value, for: emailKey) }
        if let stamp = expiresAt {
            KeychainStore.set(String(stamp.timeIntervalSince1970), for: expiresKey)
        }
        [accessKey, refreshKey, expiresKey, emailKey].forEach { defaults.removeObject(forKey: $0) }
    }

    var isSignedIn: Bool { email != nil }

    /// Native Sign in with Apple: the system sheet, one tap, no password.
    ///
    /// Apple returns an identity token; Supabase verifies it and issues its own
    /// session (`grant_type=id_token`). The nonce is sent hashed to Apple and
    /// raw to Supabase, which is what binds the two.
    func signInWithApple() async {
        guard RelayConfig.isConfigured else {
            lastError = "Set SupabaseURL and SupabaseAnonKey in Info.plist first."
            return
        }
        guard !busy else { return }
        busy = true
        lastError = nil
        defer { busy = false }

        do {
            let rawNonce = Self.randomNonce()
            let credential = try await requestAppleCredential(
                hashedNonce: Self.sha256Hex(rawNonce))
            guard let data = credential.identityToken,
                  let idToken = String(data: data, encoding: .utf8) else {
                throw AuthError.message("Apple did not return an identity token.")
            }
            try await exchange(idToken: idToken, nonce: rawNonce)
        } catch {
            if let authError = error as? ASAuthorizationError,
               authError.code == .canceled {
                return
            }
            lastError = error.localizedDescription
        }
    }

    private func requestAppleCredential(
        hashedNonce: String
    ) async throws -> ASAuthorizationAppleIDCredential {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = [.fullName, .email]
        request.nonce = hashedNonce
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        return try await withCheckedThrowingContinuation { continuation in
            appleContinuation = continuation
            controller.performRequests()
        }
    }

    func signOut() {
        accessToken = nil
        refreshToken = nil
        expiresAt = nil
        email = nil
        [accessKey, refreshKey, expiresKey, emailKey].forEach {
            KeychainStore.set(nil, for: $0)
            defaults.removeObject(forKey: $0)
        }
        RelayAccess.shared.forget()
    }

    /// A valid access token, refreshed if it is about to expire.
    func token() async -> String? {
        if let expiresAt, expiresAt > Date().addingTimeInterval(60), let accessToken {
            return accessToken
        }
        guard let refreshToken else { return accessToken }
        do {
            try await refresh(refreshToken)
            return accessToken
        } catch {
            return nil
        }
    }

    // MARK: - Web session

    private func presentWeb(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: Self.callbackScheme
            ) { callback, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let callback {
                    continuation.resume(returning: callback)
                } else {
                    continuation.resume(throwing: AuthError.message("No callback"))
                }
            }
            session.presentationContextProvider = self
            // Ephemeral sessions skip iOS's "wants to use <supabase-host> to
            // Sign In" prompt. The refresh token keeps the user signed in.
            session.prefersEphemeralWebBrowserSession = true
            self.session = session
            if !session.start() {
                continuation.resume(throwing: AuthError.message("Could not open the sign-in page"))
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            return window ?? ASPresentationAnchor()
        }
    }

    // MARK: - Tokens

    private func exchange(code: String, verifier: String) async throws {
        var request = URLRequest(url: URL(string: RelayConfig.supabaseURL + "/auth/v1/token?grant_type=pkce")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.addValue(RelayConfig.anonKey, forHTTPHeaderField: "apikey")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "auth_code": code,
            "code_verifier": verifier,
        ])
        try await perform(request)
    }

    private func exchange(idToken: String, nonce: String) async throws {
        var request = URLRequest(
            url: URL(string: RelayConfig.supabaseURL + "/auth/v1/token?grant_type=id_token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.addValue(RelayConfig.anonKey, forHTTPHeaderField: "apikey")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "provider": "apple",
            "id_token": idToken,
            "nonce": nonce,
        ])
        try await perform(request)
    }

    private func refresh(_ token: String) async throws {
        var request = URLRequest(url: URL(string: RelayConfig.supabaseURL + "/auth/v1/token?grant_type=refresh_token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.addValue(RelayConfig.anonKey, forHTTPHeaderField: "apikey")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["refresh_token": token])
        try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let text = String(decoding: data, as: UTF8.self)
            throw AuthError.message("Sign-in failed: \(text)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            throw AuthError.message("Sign-in response had no token")
        }
        accessToken = access
        refreshToken = json["refresh_token"] as? String
        let seconds = json["expires_in"] as? Double ?? 3600
        expiresAt = Date().addingTimeInterval(seconds)
        if let user = json["user"] as? [String: Any] {
            email = user["email"] as? String
        }

        KeychainStore.set(access, for: accessKey)
        KeychainStore.set(refreshToken, for: refreshKey)
        KeychainStore.set(expiresAt.map { String($0.timeIntervalSince1970) }, for: expiresKey)
        KeychainStore.set(email, for: emailKey)
        [accessKey, refreshKey, expiresKey, emailKey].forEach { defaults.removeObject(forKey: $0) }
    }

    // MARK: - PKCE

    private static func randomString(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    private static func randomNonce(length: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Native Sign in with Apple

extension GoogleAuth: ASAuthorizationControllerDelegate,
                      ASAuthorizationControllerPresentationContextProviding {
    nonisolated func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        Task { @MainActor in
            if let credential = authorization.credential
                as? ASAuthorizationAppleIDCredential {
                self.appleContinuation?.resume(returning: credential)
            } else {
                self.appleContinuation?.resume(
                    throwing: AuthError.message("Apple returned an unexpected credential."))
            }
            self.appleContinuation = nil
        }
    }

    nonisolated func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: Error
    ) {
        Task { @MainActor in
            self.appleContinuation?.resume(throwing: error)
            self.appleContinuation = nil
        }
    }

    nonisolated func presentationAnchor(
        for controller: ASAuthorizationController
    ) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
            let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            return window ?? ASPresentationAnchor()
        }
    }
}

enum AuthError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): text
        }
    }
}
