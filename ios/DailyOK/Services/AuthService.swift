import Foundation
import Security
import Supabase
import AuthenticationServices
import CryptoKit

actor AuthService {
    static let shared = AuthService()

    private var supabase: SupabaseClient { SupabaseService.shared.client }

    /// Stored nonce for the current Apple Sign-In flow (SHA256-hashed version sent to Apple)
    private var currentNonce: String?

    // MARK: - Apple Sign-In

    /// Generate a cryptographic nonce for Apple Sign-In (prevents replay attacks).
    /// Call this before presenting the Apple Sign-In sheet, and pass the raw nonce
    /// into the ASAuthorizationAppleIDRequest.
    func generateNonce() throws -> String {
        guard let nonce = randomNonceString(length: 32) else {
            throw AuthError.missingNonce
        }
        currentNonce = nonce
        return nonce
    }

    /// Returns the SHA256 hash of a nonce string (Apple requires the hashed version).
    func sha256(_ input: String) -> String {
        let data = Data(input.utf8)
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    func signInWithApple(credential: ASAuthorizationAppleIDCredential, rawNonce: String) async throws -> AppUser {
        guard let identityToken = credential.identityToken,
              let tokenString = String(data: identityToken, encoding: .utf8) else {
            throw AuthError.invalidCredential
        }

        let session = try await supabase.auth.signInWithIdToken(
            credentials: .init(
                provider: .apple,
                idToken: tokenString,
                nonce: rawNonce
            )
        )

        // Apple only provides name and email on the FIRST sign-in.
        // On subsequent sign-ins, these fields are nil.
        // We must only update displayName if Apple actually provided it.
        let appleProvidedName: String? = {
            guard let fullName = credential.fullName else { return nil }
            let formatter = PersonNameComponentsFormatter()
            let name = formatter.string(from: fullName)
            return name.isEmpty ? nil : name
        }()

        let appleProvidedEmail = credential.email

        // First, check if user profile already exists
        let existingUser: AppUser? = try? await supabase
            .from("users")
            .select()
            .eq("id", value: session.user.id.uuidString)
            .single()
            .execute()
            .value

        if let existing = existingUser {
            // Only update fields that Apple actually provided (non-nil)
            var updates: [String: String] = [
                "timezone": TimeZone.current.identifier,
            ]
            if let name = appleProvidedName {
                updates["display_name"] = name
            }
            if let email = appleProvidedEmail {
                updates["email"] = email
            }

            let user: AppUser = try await supabase
                .from("users")
                .update(updates)
                .eq("id", value: existing.id.uuidString)
                .select()
                .single()
                .execute()
                .value

            // Persist the Apple user ID for revocation checks
            persistAppleUserID(credential.user)

            return user
        } else {
            // First-time sign-in — create user profile
            let user: AppUser = try await supabase
                .from("users")
                .insert([
                    "id": session.user.id.uuidString,
                    "email": appleProvidedEmail ?? session.user.email ?? "",
                    "display_name": appleProvidedName ?? "User",
                    "timezone": TimeZone.current.identifier,
                ])
                .select()
                .single()
                .execute()
                .value

            persistAppleUserID(credential.user)

            return user
        }
    }

    // MARK: - Link Apple ID

    /// Link an Apple identity to the currently signed-in user.
    /// This allows users who signed up with email/phone to later use "Sign in with Apple."
    func linkAppleID(credential: ASAuthorizationAppleIDCredential, rawNonce: String) async throws {
        guard let identityToken = credential.identityToken,
              let tokenString = String(data: identityToken, encoding: .utf8) else {
            throw AuthError.invalidCredential
        }

        guard let session = try? await supabase.auth.session else {
            throw AuthError.userNotFound
        }

        // Send the Apple identity token to our edge function which verifies it
        // and links the identity in auth.identities via the admin API.
        let hashedNonce = sha256(rawNonce)
        try await EdgeFunctionsClient.invoke(
            "link-apple-id",
            body: [
                "identity_token": tokenString,
                "nonce": hashedNonce,
            ]
        )

        // Persist the Apple user ID for revocation checks
        persistAppleUserID(credential.user)
    }

    /// Push the device's current IANA timezone to `users.timezone` when it
    /// differs from the stored value. The edge-function dedup and the owner
    /// dashboard's "today" window both key off this column, so a stale value
    /// (user traveled, new device, wrong region on first signup) produces
    /// off-by-hours bugs. Best-effort: silent no-op on any failure.
    func syncTimezoneIfChanged() async {
        guard let session = try? await supabase.auth.session else { return }
        let deviceTz = TimeZone.current.identifier
        guard !deviceTz.isEmpty else { return }

        struct TimezoneOnly: Decodable { let timezone: String? }
        let stored: TimezoneOnly? = try? await supabase
            .from("users")
            .select("timezone")
            .eq("id", value: session.user.id.uuidString)
            .single()
            .execute()
            .value

        guard stored?.timezone != deviceTz else { return }

        _ = try? await supabase
            .from("users")
            .update(["timezone": deviceTz])
            .eq("id", value: session.user.id.uuidString)
            .execute()
    }

    /// Save the signed-in user's own name.
    func updateDisplayName(_ name: String) async throws {
        let session = try await supabase.auth.session
        try await supabase
            .from("users")
            .update(["display_name": name])
            .eq("id", value: session.user.id.uuidString)
            .execute()
    }

    /// Check if the current user has an Apple identity linked.
    func hasLinkedAppleID() async -> Bool {
        guard let session = try? await supabase.auth.session else { return false }

        let result: Bool? = try? await supabase
            .rpc("has_apple_identity", params: ["p_user_id": session.user.id.uuidString])
            .execute()
            .value

        return result ?? false
    }

    // MARK: - Email Auth

    func signInWithEmail(email: String, password: String) async throws -> AppUser {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateEmail(trimmedEmail)

        let session = try await supabase.auth.signIn(email: trimmedEmail, password: password)

        return try await findOrCreateUserProfile(
            userId: session.user.id,
            email: trimmedEmail,
            displayName: nil
        )
    }

    func signUpWithEmail(email: String, password: String, displayName: String) async throws -> AppUser {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        try validateEmail(trimmedEmail)
        try validatePassword(password)

        guard !trimmedName.isEmpty else {
            throw AuthError.invalidDisplayName
        }

        let session = try await supabase.auth.signUp(email: trimmedEmail, password: password)

        return try await findOrCreateUserProfile(
            userId: session.user.id,
            email: trimmedEmail,
            displayName: trimmedName
        )
    }

    /// Fetch existing user profile, or create one if it doesn't exist yet.
    private func findOrCreateUserProfile(userId: UUID, email: String?, displayName: String?, phone: String? = nil) async throws -> AppUser {
        // Distinguish "profile doesn't exist" (empty result) from "the lookup
        // failed" (network blip / RLS / timeout). The old `try?` + `.single()`
        // collapsed BOTH to nil, which then fell through to the upsert below and
        // — because the row already existed — OVERWROTE the real display_name
        // with "User" and re-set the email. Fetch as an array with a limit so a
        // genuine not-found is an empty array, while a transient error THROWS and
        // propagates instead of clobbering the profile.
        let existing: [AppUser] = try await supabase
            .from("users")
            .select()
            .eq("id", value: userId.uuidString)
            .limit(1)
            .execute()
            .value

        if let existing = existing.first { return existing }

        // Profile doesn't exist — create it
        var fields: [String: String] = [
            "id": userId.uuidString,
            "email": email ?? "",
            "display_name": displayName ?? "User",
            "timezone": TimeZone.current.identifier,
        ]
        if let phone {
            fields["phone"] = phone
        }

        let user: AppUser = try await supabase
            .from("users")
            .upsert(fields)
            .select()
            .single()
            .execute()
            .value

        return user
    }

    // MARK: - Phone OTP Auth

    /// Send a one-time passcode to the given phone number via SMS.
    func sendPhoneOTP(phone: String) async throws {
        let normalized = normalizePhone(phone)
        try await supabase.auth.signInWithOTP(phone: normalized)
    }

    /// Verify the OTP code and sign the user in.
    func verifyPhoneOTP(phone: String, code: String) async throws -> AppUser {
        let normalized = normalizePhone(phone)
        let session = try await supabase.auth.verifyOTP(
            phone: normalized,
            token: code,
            type: .sms
        )

        return try await findOrCreateUserProfile(
            userId: session.user.id,
            email: nil,
            displayName: nil,
            phone: normalized
        )
    }

    /// Normalize a US phone number to +1XXXXXXXXXX format.
    private func normalizePhone(_ phone: String) -> String {
        let digits = phone.filter(\.isNumber)
        if digits.count == 10 {
            return "+1\(digits)"
        } else if digits.count == 11, digits.hasPrefix("1") {
            return "+\(digits)"
        }
        return phone.hasPrefix("+") ? phone : "+\(digits)"
    }

    // MARK: - Password Reset

    /// Send a password reset email. Does not reveal whether the email exists.
    ///
    /// The reset email carries BOTH a link and a 6-digit code. This app uses the
    /// CODE (see verifyRecoveryCode below) and deliberately passes no redirectTo:
    /// dailyok.net serves marketing pages and has no auth callback route, so the
    /// link has nowhere useful to land whatever we point it at.
    func resetPassword(email: String) async throws {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateEmail(trimmedEmail)
        try await supabase.auth.resetPasswordForEmail(trimmedEmail)
    }

    /// Verify the 6-digit recovery code from the reset email, which establishes a
    /// session just long enough to set a new password.
    ///
    /// GoTrue's default recovery template emits "Alternatively, enter the code:
    /// {{ .Token }}" alongside the link, so the code is already in every reset
    /// email that has ever been sent. Unlike the link it needs no redirect, no
    /// allow-list entry and no web page, which is why it is the path a native app
    /// should take.
    func verifyRecoveryCode(email: String, code: String) async throws {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateEmail(trimmedEmail)

        // Strip formatting the user may have pasted in from the email body.
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { throw AuthError.invalidRecoveryCode }

        _ = try await supabase.auth.verifyOTP(
            email: trimmedEmail,
            token: digits,
            type: .recovery
        )
    }

    /// Set a new password on the session established by verifyRecoveryCode.
    ///
    /// Validated with the same rules as signup: a reset is the one moment a weak
    /// password could otherwise slip past the signup checks entirely.
    func updatePassword(_ newPassword: String) async throws {
        try validatePassword(newPassword)
        _ = try await supabase.auth.update(user: UserAttributes(password: newPassword))
    }

    // MARK: - Session Management

    func signOut() async throws {
        clearAppleUserID()
        try await supabase.auth.signOut()
    }

    /// Erases the signed-in account on the server, which also tells the family's
    /// owner. The caller signs out afterwards.
    func deleteAccount() async throws {
        let userId = try await supabase.auth.session.user.id
        try await supabase
            .rpc("delete_user_account", params: ["p_user_id": userId.uuidString])
            .execute()
    }

    /// Resolve the signed-in user's profile.
    ///
    /// Returns `nil` ONLY when there is no auth session (genuinely signed out).
    /// When a session IS present but the profile fetch fails transiently, this
    /// THROWS rather than returning nil — the previous `try?` -> nil made a
    /// network blip on foreground indistinguishable from a signed-out state and
    /// bounced a logged-in user to the sign-in screen. Callers must not treat a
    /// thrown error here as "signed out" (see `AuthViewModel.checkSession`).
    ///
    /// Also THROWS (rather than returning nil) when a session is stored on the
    /// device but can't be validated right now because there's no network —
    /// typically an offline cold launch with an expired access token, where the
    /// SDK's refresh fails with a URLError. That is "can't refresh right now",
    /// not "signed out": returning nil there signed a receiver with no signal
    /// out and took away their I'm OK button. Only a definitive answer (no
    /// stored session at all, or the server rejecting the refresh) returns nil.
    func currentSession() async throws -> AppUser? {
        let session: Session
        do {
            session = try await supabase.auth.session
        } catch {
            if Self.isSessionUnreachable(error, hasStoredSession: supabase.auth.currentSession != nil) {
                throw error
            }
            return nil
        }

        let user: AppUser = try await supabase
            .from("users")
            .select()
            .eq("id", value: session.user.id.uuidString)
            .single()
            .execute()
            .value

        return user
    }

    /// True when a failure to load the auth session means "can't reach the
    /// server right now" rather than "signed out": a session is still stored on
    /// the device and the failure is a connectivity error. A server rejection of
    /// the refresh token (an `AuthError`), or no stored session at all, is a
    /// definitive sign-out.
    nonisolated static func isSessionUnreachable(_ error: Error, hasStoredSession: Bool) -> Bool {
        hasStoredSession && OfflineCheckInService.isConnectivityError(error)
    }

    /// Check if the Apple credential is still valid (not revoked). Returns true
    /// (stay signed in) for accounts that didn't use Sign in with Apple, and is
    /// deliberately conservative: only a *genuine* `.revoked` state signs the
    /// user out. `.notFound`/`.transferred` are ambiguous (and `.notFound` can
    /// occur transiently), and a thrown error is treated as transient — none of
    /// those should nuke an otherwise-valid Supabase session.
    /// Should be called on app launch and periodically.
    func checkAppleCredentialStatus() async -> Bool {
        // Only meaningful for accounts linked to an Apple identity.
        guard let appleUserID = getPersistedAppleUserID() else { return true }

        let provider = ASAuthorizationAppleIDProvider()
        do {
            let state = try await provider.credentialState(forUserID: appleUserID)
            return state != .revoked
        } catch {
            return true // Don't sign out on transient errors
        }
    }

    // MARK: - Validation

    private func validateEmail(_ email: String) throws {
        let emailRegex = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$/
        guard email.wholeMatch(of: emailRegex) != nil else {
            throw AuthError.invalidEmail
        }
    }

    private static let commonPasswords: Set<String> = [
        "password", "123456789", "1234567890", "qwerty1234", "iloveyou1",
        "password1", "password12", "password123", "letmein123", "welcome123",
        "monkey1234", "dragon1234", "master1234", "qwertyuiop", "1234567891",
        "trustno1A", "sunshine12", "princess12", "football12", "charlie123",
        "shadow1234", "michael123", "jennifer12", "hunter1234", "thomas1234",
        "jordan1234", "mustang123", "access1234", "123456789a", "abcdefghij",
    ]

    private func validatePassword(_ password: String) throws {
        guard password.count >= 10 else {
            throw AuthError.passwordTooShort
        }
        guard password.count <= 128 else {
            throw AuthError.passwordTooWeak
        }
        let hasUppercase = password.contains(where: { $0.isUppercase })
        let hasLowercase = password.contains(where: { $0.isLowercase })
        let hasNumber = password.contains(where: { $0.isNumber })
        guard hasUppercase && hasLowercase && hasNumber else {
            throw AuthError.passwordTooWeak
        }
        guard !Self.commonPasswords.contains(password.lowercased()) else {
            throw AuthError.passwordTooWeak
        }
    }

    // MARK: - Apple User ID Persistence (Keychain)

    private let appleUserIDKey = "appleUserID"

    private func persistAppleUserID(_ userID: String) {
        _ = KeychainService.save(key: appleUserIDKey, value: userID)
    }

    private func getPersistedAppleUserID() -> String? {
        KeychainService.load(key: appleUserIDKey)
    }

    private func clearAppleUserID() {
        KeychainService.delete(key: appleUserIDKey)
    }

    // MARK: - Nonce Generation

    /// Cryptographically-random nonce, or `nil` if the system CSPRNG fails.
    /// Never falls back to a non-cryptographic value (e.g. `UUID()`), which would
    /// undermine Apple Sign-In's replay protection. Callers must treat `nil` as a
    /// failed attempt and retry.
    private func randomNonceString(length: Int = 32) -> String? {
        precondition(length > 0)
        var randomBytes = [UInt8](repeating: 0, count: length)
        let errorCode = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        guard errorCode == errSecSuccess else { return nil }
        let charset: [Character] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-._")
        return String(randomBytes.map { charset[Int($0) % charset.count] })
    }
}

// MARK: - Auth Errors

enum AuthError: LocalizedError {
    case invalidCredential
    case missingNonce
    case userNotFound
    case invalidEmail
    case passwordTooShort
    case passwordTooWeak
    case invalidDisplayName
    case credentialRevoked
    case invalidRecoveryCode

    var errorDescription: String? {
        switch self {
        case .invalidCredential: return "Invalid sign-in credential."
        case .missingNonce: return "Sign-in security check failed. Please try again."
        case .userNotFound: return "User not found."
        case .invalidEmail: return "Please enter a valid email address."
        case .passwordTooShort: return "Password must be at least 10 characters."
        case .passwordTooWeak: return "Password must contain uppercase, lowercase, and a number. Avoid common passwords."
        case .invalidDisplayName: return "Please enter your name."
        case .credentialRevoked: return "Your Apple ID access has been revoked. Please sign in again."
        case .invalidRecoveryCode: return "Enter the 6-digit code from your reset email."
        }
    }
}

/// The last profile loaded for each signed-in user on this device, so an
/// offline cold launch can stay signed in with something to show (the
/// receiver's check-in home needs `currentUser`). Keyed per user id, so a
/// different account signing in never inherits it; removed on sign-out.
/// New keys only — nothing existing is renamed.
enum CachedProfileStore {
    private static let keyPrefix = "dailyok.cachedProfile."

    static func save(_ user: AppUser, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(user) else { return }
        defaults.set(data, forKey: keyPrefix + user.id.uuidString)
    }

    static func load(for userId: UUID, defaults: UserDefaults = .standard) -> AppUser? {
        guard let data = defaults.data(forKey: keyPrefix + userId.uuidString) else { return nil }
        return try? JSONDecoder().decode(AppUser.self, from: data)
    }

    static func remove(for userId: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: keyPrefix + userId.uuidString)
    }
}
