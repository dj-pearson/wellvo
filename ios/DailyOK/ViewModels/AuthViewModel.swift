import SwiftUI
import AuthenticationServices
import CryptoKit
import Security
import os
import Supabase

enum AuthState: Equatable {
    case loading
    case unauthenticated
    case authenticated
}

/// The collaborators `AuthViewModel.signOut` tears down.
///
/// Exists so the teardown can be asserted (US-IOS141). US-IOS140 was a bug where
/// a thrown server revoke skipped every one of these — including clearing the
/// shared Keychain tokens the widget, watch and Siri authenticate with — and
/// nothing could have caught it, because signOut reached five singletons
/// directly and a test had no way to observe any of them.
///
/// Deliberately narrow. This is the sign-out path, not a dependency container
/// for the whole view model.
struct SignOutDependencies {
    /// Runs BEFORE the revoke — it needs the session to know whose token row to
    /// deactivate (US-IOS142).
    var deactivatePushToken: @MainActor () async -> Void
    var revokeServerSession: @MainActor () async throws -> Void
    var resetBiometric: @MainActor () async -> Void
    var stopHeartbeat: @MainActor () -> Void
    var resetReconcileLatch: @MainActor () -> Void
    var clearSharedSession: @MainActor () -> Void

    @MainActor
    static var live: SignOutDependencies {
        SignOutDependencies(
            deactivatePushToken: { await PushNotificationService.shared.deactivateCurrentDeviceToken() },
            revokeServerSession: { try await AuthService.shared.signOut() },
            resetBiometric: { await BiometricService.shared.reset() },
            stopHeartbeat: { HeartbeatService.shared.stop() },
            resetReconcileLatch: { SubscriptionService.shared.resetReconcileLatch() },
            clearSharedSession: { SharedCheckInPublisher.clear() }
        )
    }
}

@MainActor
final class AuthViewModel: ObservableObject {
    @Published var authState: AuthState = .loading
    @Published var currentUser: AppUser? {
        didSet {
            // Keep the offline-launch profile cache in step: every profile we
            // load is remembered for this user, and signing out (any path that
            // clears currentUser) forgets it.
            if let currentUser {
                CachedProfileStore.save(currentUser)
            } else if let oldValue {
                CachedProfileStore.remove(for: oldValue.id)
                UrgentContactStore.remove(for: oldValue.id)
            }
        }
    }
    @Published var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @Published var isLoading = false

    // Account deletion
    @Published private(set) var isDeletingAccount = false
    @Published var accountDeletionError: String? {
        didSet { ReviewPromptService.noteError(accountDeletionError) }
    }

    // Sign-up fields
    @Published var email = ""
    @Published var password = ""
    @Published var displayName = ""

    // Phone OTP fields
    @Published var phoneNumber = ""
    @Published var otpCode = ""
    @Published var isAwaitingOTP = false
    /// Seconds remaining before the user can request another SMS code. 0 = ready.
    @Published var otpResendCooldown = 0
    private var resendTimer: Task<Void, Never>?

    // Password reset
    @Published var isResettingPassword = false
    @Published var resetPasswordMessage: String?
    /// Where the user is in the reset flow. The emailed LINK is not usable by
    /// this app (dailyok.net has no auth callback route), so recovery runs on the
    /// 6-digit code that arrives in the same email.
    @Published var resetStage: PasswordResetStage = .request
    @Published var recoveryCode = ""
    @Published var newPassword = ""

    enum PasswordResetStage {
        case request      // asking for the email address
        case enterCode    // email sent; user types the 6-digit code
        case setPassword  // code accepted; a session exists, take the new password
        case done
    }

    // Biometric
    @Published var showBiometricPrompt = false
    @Published var biometricLocked = false

    // Rate limiting
    @Published var authLockoutMessage: String?
    @Published var authLockoutSecondsRemaining: Int = 0
    private var failedAttempts: Int {
        get { UserDefaults.standard.integer(forKey: "auth_failed_attempts") }
        set { UserDefaults.standard.set(newValue, forKey: "auth_failed_attempts") }
    }
    private var lockoutUntil: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: "auth_lockout_until")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0, forKey: "auth_lockout_until")
        }
    }
    private var lockoutTimer: Task<Void, Never>?
    private var otpVerifyAttempts: Int = 0
    private static let maxOTPAttempts = 5

    /// The raw nonce generated for the current Apple Sign-In attempt.
    /// Stored in Keychain so it survives view recreation and SwiftUI lifecycle events.
    private var currentRawNonce: String? {
        get { KeychainService.load(key: "apple_signin_nonce") }
        set {
            if let newValue {
                _ = KeychainService.save(key: "apple_signin_nonce", value: newValue)
            } else {
                KeychainService.delete(key: "apple_signin_nonce")
            }
            // Migrate: remove old UserDefaults storage
            UserDefaults.standard.removeObject(forKey: "apple_signin_nonce")
        }
    }

    /// Supabase auth state listener handle
    private var authStateTask: Task<Void, Never>?
    /// Token for the block-based Apple-revocation observer. `removeObserver(self)`
    /// does NOT remove block observers (self isn't the observer — this token is),
    /// so it must be retained and removed explicitly.
    private var appleRevocationObserver: NSObjectProtocol?

    /// Overridden by tests; nil means the live singletons.
    var signOutDependencies: SignOutDependencies?
    /// Same, for `deleteAccount`.
    var accountDeletionDependencies: AccountDeletionDependencies?

    /// `bootstrap: false` skips the session/Apple-credential work below, which is
    /// network-bound and would race a test's assertions. Defaults to true, so
    /// every app call site is unchanged.
    init(bootstrap: Bool = true) {
        guard bootstrap else { return }
        Task {
            await checkSession()
            listenForAuthStateChanges()
            await checkAppleCredentialRevocation()
            registerForAppleRevocationNotification()
        }
    }

    deinit {
        authStateTask?.cancel()
        if let appleRevocationObserver {
            NotificationCenter.default.removeObserver(appleRevocationObserver)
        }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Session Management

    func checkSession() async {
        // Before the session is touched (launch and every foreground): if an
        // extension rotated the refresh token while the app wasn't running,
        // take the rotated pair into the SDK — otherwise `currentSession()`
        // refreshes with the consumed token and signs the user out.
        await SupabaseService.shared.adoptNewerSharedSessionIfNeeded()
        do {
            if let user = try await AuthService.shared.currentSession() {
                currentUser = user
                authState = .authenticated
                // Drive the last-seen heartbeat only while signed in.
                HeartbeatService.shared.start()
            } else {
                // Definitively signed out (no stored session, or the server
                // rejected the refresh). Clear the profile too, so its offline
                // launch cache (removed in `currentUser.didSet`) can't restore
                // this account on a later launch with no signal.
                currentUser = nil
                authState = .unauthenticated
                HeartbeatService.shared.stop()
            }
        } catch {
            // A thrown error means the auth session may still be valid but the
            // profile fetch failed transiently (network blip on foreground /
            // resume). Do NOT sign the user out over that — keep the existing
            // authenticated session if we already have a user. Only fall back to
            // unauthenticated on a cold start where we never loaded a profile.
            if currentUser != nil {
                authState = .authenticated
            } else if let cached = Self.offlineLaunchProfile(
                for: error,
                storedSessionUserId: SupabaseService.shared.client.auth.currentSession?.user.id,
                cachedProfile: { CachedProfileStore.load(for: $0) }
            ) {
                // Cold launch with no signal: the session is still on the
                // device but couldn't be refreshed / the profile couldn't load.
                // Stay signed in with the last known profile so a receiver keeps
                // the I'm OK button (check-ins queue offline). The heartbeat
                // no-ops until the session can be loaded again.
                Log.auth.info("Offline launch: staying signed in with cached profile")
                currentUser = cached
                authState = .authenticated
                HeartbeatService.shared.start()
            } else {
                authState = .unauthenticated
                HeartbeatService.shared.stop()
            }
        }
    }

    /// The profile to stay signed in with when `checkSession` fails and no
    /// profile has been loaded this launch. Non-nil only for a connectivity
    /// failure while a session is still stored on the device and a profile for
    /// that same user was cached on an earlier launch. Anything else — a server
    /// rejection, no stored session, no cache — means signed out, as before.
    nonisolated static func offlineLaunchProfile(
        for error: Error,
        storedSessionUserId: UUID?,
        cachedProfile: (UUID) -> AppUser?
    ) -> AppUser? {
        guard let userId = storedSessionUserId,
              AuthService.isSessionUnreachable(error, hasStoredSession: true),
              let profile = cachedProfile(userId),
              profile.id == userId else { return nil }
        return profile
    }

    /// Listen for Supabase auth state changes (token refresh, session expiry)
    private func listenForAuthStateChanges() {
        authStateTask = Task {
            for await (event, _) in SupabaseService.shared.client.auth.authStateChanges {
                switch event {
                case .signedIn:
                    if currentUser == nil {
                        await checkSession()
                    }
                case .signedOut, .userDeleted:
                    currentUser = nil
                    authState = .unauthenticated
                    clearFormFields()
                case .tokenRefreshed:
                    // Supabase access tokens last ~1h. Re-mirror the refreshed
                    // token into the shared Keychain so the Notification Service
                    // Extension, widgets, Siri, and watch keep a valid token —
                    // otherwise confirm-delivery / background check-ins start
                    // 401ing after the first refresh (US-IOS084).
                    await SupabaseService.shared.syncAccessTokenToExtension()
                default:
                    break
                }
            }
        }
    }

    // MARK: - Apple Sign-In

    /// Prepare the Apple Sign-In request.
    /// Call this from the SignInWithAppleButton's `onRequest` closure.
    func configureAppleSignInRequest(_ request: ASAuthorizationAppleIDRequest) {
        request.requestedScopes = [.fullName, .email]
        guard let rawNonce = Self.randomNonceString() else {
            // CSPRNG failed: abort this attempt rather than fall back to a
            // non-cryptographic UUID nonce. Leaving currentRawNonce nil makes the
            // result handler reject the credential and ask the user to retry.
            currentRawNonce = nil
            errorMessage = String(localized: "Couldn't start a secure sign-in. Please try again.")
            return
        }
        currentRawNonce = rawNonce
        request.nonce = Self.sha256(rawNonce)
    }

    // MARK: - Nonce Helpers (synchronous, no actor hop needed)

    private static func sha256(_ input: String) -> String {
        let data = Data(input.utf8)
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    /// Returns a cryptographically-random nonce, or `nil` if the system CSPRNG
    /// fails. Callers must treat `nil` as a fatal-for-this-attempt error and
    /// retry — never substitute a non-cryptographic value (a UUID nonce would
    /// weaken the replay protection Apple Sign-In relies on).
    private static func randomNonceString(length: Int = 32) -> String? {
        var randomBytes = [UInt8](repeating: 0, count: length)
        let errorCode = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        guard errorCode == errSecSuccess else { return nil }
        let charset: [Character] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        return String(randomBytes.map { charset[Int($0) % charset.count] })
    }

    func signInWithApple(_ result: Result<ASAuthorization, Error>) async {
        isLoading = true
        errorMessage = nil

        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                errorMessage = String(localized: "Invalid Apple credential")
                isLoading = false
                return
            }
            guard let rawNonce = currentRawNonce else {
                errorMessage = String(localized: "Sign-in security check failed. Please try again.")
                isLoading = false
                return
            }
            do {
                currentUser = try await AuthService.shared.signInWithApple(credential: credential, rawNonce: rawNonce)
                currentRawNonce = nil
                authState = .authenticated
                clearFormFields()
                await checkBiometricSetupPrompt()
            } catch {
                errorMessage = error.localizedDescription
            }

        case .failure(let error):
            // Don't show error if user cancelled
            if (error as? ASAuthorizationError)?.code != .canceled {
                errorMessage = error.localizedDescription
            }
        }

        isLoading = false
    }

    // MARK: - Link Apple ID

    @Published var hasLinkedApple = false
    @Published var isLinkingApple = false
    @Published var linkAppleMessage: String?

    /// Check whether the current user already has a linked Apple identity.
    func checkAppleLinkStatus() async {
        hasLinkedApple = await AuthService.shared.hasLinkedAppleID()
    }

    /// Configure an Apple Sign-In request for identity linking (reuses nonce logic).
    func configureAppleLinkRequest(_ request: ASAuthorizationAppleIDRequest) {
        request.requestedScopes = [.email]
        guard let rawNonce = Self.randomNonceString() else {
            currentRawNonce = nil
            linkAppleMessage = String(localized: "Couldn't start a secure sign-in. Please try again.")
            return
        }
        currentRawNonce = rawNonce
        request.nonce = Self.sha256(rawNonce)
    }

    /// Handle the Apple Sign-In result for identity linking.
    func linkAppleID(_ result: Result<ASAuthorization, Error>) async {
        isLinkingApple = true
        linkAppleMessage = nil

        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                linkAppleMessage = String(localized: "Invalid Apple credential")
                isLinkingApple = false
                return
            }
            guard let rawNonce = currentRawNonce else {
                linkAppleMessage = String(localized: "Security check failed. Please try again.")
                isLinkingApple = false
                return
            }
            do {
                try await AuthService.shared.linkAppleID(credential: credential, rawNonce: rawNonce)
                currentRawNonce = nil
                hasLinkedApple = true
                linkAppleMessage = String(localized: "Apple ID linked successfully!")
            } catch {
                linkAppleMessage = error.localizedDescription
            }

        case .failure(let error):
            if (error as? ASAuthorizationError)?.code != .canceled {
                linkAppleMessage = error.localizedDescription
            }
        }

        isLinkingApple = false
    }

    // MARK: - Email Auth

    func signInWithEmail() async {
        guard !email.isEmpty, !password.isEmpty else {
            errorMessage = String(localized: "Please fill in all fields")
            return
        }
        guard !isLockedOut() else { return }

        isLoading = true
        errorMessage = nil

        do {
            currentUser = try await AuthService.shared.signInWithEmail(email: email, password: password)
            authState = .authenticated
            resetFailedAttempts()
            clearFormFields()
            await checkBiometricSetupPrompt()
        } catch {
            errorMessage = error.localizedDescription
            password = "" // Clear password on failure
            recordFailedAttempt()
        }

        isLoading = false
    }

    /// Lightweight RFC-ish email format check so we don't tell the user a reset
    /// link is on the way (or attempt a sign-up) for an obviously-invalid address.
    func isValidEmail(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil
    }

    /// The displayed sign-up password policy, enforced client-side.
    var passwordMeetsPolicy: Bool { PasswordStrength.meetsPolicy(password) }

    func signUpWithEmail() async {
        guard !email.isEmpty, !password.isEmpty, !displayName.isEmpty else {
            errorMessage = String(localized: "Please fill in all fields")
            return
        }
        guard isValidEmail(email) else {
            errorMessage = String(localized: "Please enter a valid email address")
            return
        }
        guard passwordMeetsPolicy else {
            errorMessage = String(localized: "Password must be 10+ characters with an uppercase letter, a lowercase letter, and a number.")
            return
        }
        guard !isLockedOut() else { return }

        isLoading = true
        errorMessage = nil

        do {
            currentUser = try await AuthService.shared.signUpWithEmail(
                email: email,
                password: password,
                displayName: displayName
            )
            authState = .authenticated
            resetFailedAttempts()
            clearFormFields()
            await checkBiometricSetupPrompt()
        } catch {
            errorMessage = error.localizedDescription
            password = "" // Clear password on failure
            recordFailedAttempt()
        }

        isLoading = false
    }

    // MARK: - Phone OTP Auth

    func sendPhoneOTP() async {
        let cleaned = phoneNumber.filter(\.isNumber)
        guard cleaned.count >= 10 else {
            errorMessage = String(localized: "Please enter a valid phone number")
            return
        }
        guard !isLockedOut() else { return }

        isLoading = true
        errorMessage = nil

        do {
            try await AuthService.shared.sendPhoneOTP(phone: phoneNumber)
            isAwaitingOTP = true
            otpVerifyAttempts = 0
            startResendCooldown()
        } catch {
            errorMessage = String(localized: "Could not send verification code. Please try again.")
            recordFailedAttempt()
        }

        isLoading = false
    }

    /// Re-send the SMS code (US-IOS103). No-op while the cooldown is active so we
    /// don't spam the SMS gateway (and hit its rate limit).
    func resendPhoneOTP() async {
        guard otpResendCooldown == 0 else { return }
        await sendPhoneOTP()
    }

    private func startResendCooldown() {
        resendTimer?.cancel()
        otpResendCooldown = 30
        resendTimer = Task {
            while !Task.isCancelled, otpResendCooldown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                otpResendCooldown -= 1
            }
        }
    }

    func verifyPhoneOTP() async {
        guard otpCode.count == 6 else {
            errorMessage = String(localized: "Please enter the 6-digit code")
            return
        }
        guard !isLockedOut() else { return }

        otpVerifyAttempts += 1
        if otpVerifyAttempts > Self.maxOTPAttempts {
            errorMessage = String(localized: "Too many attempts. Please request a new code.")
            isAwaitingOTP = false
            otpCode = ""
            otpVerifyAttempts = 0
            return
        }

        isLoading = true
        errorMessage = nil

        do {
            currentUser = try await AuthService.shared.verifyPhoneOTP(phone: phoneNumber, code: otpCode)
            authState = .authenticated
            resetFailedAttempts()
            clearFormFields()
            await checkBiometricSetupPrompt()
        } catch {
            errorMessage = String(localized: "Invalid code. Please try again. (\(Self.maxOTPAttempts - otpVerifyAttempts) attempts remaining)")
            otpCode = ""
            recordFailedAttempt()
        }

        isLoading = false
    }

    // MARK: - Password Reset

    func sendPasswordReset() async {
        guard !email.isEmpty else {
            errorMessage = String(localized: "Please enter your email address")
            return
        }
        guard isValidEmail(email) else {
            // Don't show the "link sent" success for an obviously-wrong address —
            // the user would wait for an email that can never arrive.
            errorMessage = String(localized: "Please enter a valid email address")
            return
        }

        isResettingPassword = true
        errorMessage = nil
        resetPasswordMessage = nil

        do {
            try await AuthService.shared.resetPassword(email: email)
            // Always show same message to avoid user enumeration
            resetPasswordMessage = String(localized: "If an account exists with that email, we've sent a 6-digit code.")
        } catch {
            // Don't reveal whether the email exists
            resetPasswordMessage = String(localized: "If an account exists with that email, we've sent a 6-digit code.")
        }

        // Advance on BOTH branches. Which one we took is exactly the fact we are
        // refusing to disclose, so holding the code screen back on failure would
        // leak account existence through the UI after hiding it in the copy.
        resetStage = .enterCode
        isResettingPassword = false
    }

    /// Verify the 6-digit code from the reset email. On success GoTrue returns a
    /// session, which is what makes the password update below possible.
    func verifyRecoveryCode() async {
        let digits = recoveryCode.filter(\.isNumber)
        guard digits.count == 6 else {
            errorMessage = String(localized: "Enter the 6-digit code from your email.")
            return
        }

        isResettingPassword = true
        errorMessage = nil

        do {
            try await AuthService.shared.verifyRecoveryCode(email: email, code: digits)
            resetPasswordMessage = nil
            resetStage = .setPassword
        } catch {
            // A wrong or expired code IS safe to report plainly: the user already
            // proved they hold the address by receiving one.
            errorMessage = String(localized: "That code is incorrect or has expired. Request a new one.")
        }

        isResettingPassword = false
    }

    /// Set the new password on the session established by the code.
    func submitNewPassword() async {
        isResettingPassword = true
        errorMessage = nil

        do {
            try await AuthService.shared.updatePassword(newPassword)
            resetStage = .done
            resetPasswordMessage = String(localized: "Password updated. You're signed in.")
            newPassword = ""
            recoveryCode = ""
        } catch {
            errorMessage = error.localizedDescription
        }

        isResettingPassword = false
    }

    /// Return the reset flow to its starting state (cancel, or start over after a
    /// code expires).
    func cancelPasswordReset() {
        resetStage = .request
        recoveryCode = ""
        newPassword = ""
        resetPasswordMessage = nil
        errorMessage = nil
    }

    func signOut() async {
        // Server-side revocation is best effort. It is a network call, so it
        // fails whenever the user happens to be offline — and every line below
        // used to sit inside the same `do`, so a failed revoke abandoned the
        // ENTIRE local teardown (US-IOS140). The user tapped "Sign out", saw an
        // error, and stayed signed in with:
        //   * the shared Keychain tokens still published, so the widget, watch
        //     and Siri could go on checking in as them — the one that matters,
        //     because those surfaces are reachable by whoever holds the device
        //     next
        //   * biometric still bound to the old account
        //   * the heartbeat still reporting them as active
        //   * the entitlement reconcile latch still closed, which
        //     resetReconcileLatch's own documentation says must not happen,
        //     because the next user to sign in on this device is then skipped
        //
        // Their intent is not ambiguous. Sign them out locally either way.
        let deps = signOutDependencies ?? .live

        // Before the revoke, while the session still identifies who to
        // deactivate: stop this device receiving the outgoing user's
        // notifications. Otherwise their check-in requests and family alerts keep
        // arriving on a phone that now belongs to someone else (US-IOS142).
        await deps.deactivatePushToken()

        do {
            try await deps.revokeServerSession()
        } catch {
            // Not surfaced to the user: locally they ARE signed out, and an
            // error here would say otherwise. The residual is that the refresh
            // token was not revoked server-side and stays valid until it
            // expires — worth knowing in the log, not worth blocking on.
            Log.auth.error("Server sign-out failed; clearing local session anyway: \(error.localizedDescription, privacy: .public)")
        }

        // Unconditional local teardown.
        await deps.resetBiometric()
        deps.stopHeartbeat()
        // Allow the next (possibly different) user to reconcile entitlements
        // within this same process launch.
        deps.resetReconcileLatch()
        // Drop the shared check-in snapshot so Siri/widget/watch can't act
        // on a stale session after sign-out.
        deps.clearSharedSession()
        currentUser = nil
        authState = .unauthenticated
        biometricLocked = false
        clearFormFields()
    }

    /// Delete the account, then sign out. If the server didn't confirm it, nothing on
    /// this device changes: the person stays signed in and can try again. (An answer
    /// lost on the way back counts as that too. Trying again is then harmless.)
    func deleteAccount() async {
        guard !isDeletingAccount else { return }
        isDeletingAccount = true
        defer { isDeletingAccount = false }
        accountDeletionError = nil

        let deps = accountDeletionDependencies ?? .live
        do {
            try await deps.deleteOnServer()
        } catch {
            Log.auth.error("Account deletion failed: \(error.localizedDescription, privacy: .public)")
            accountDeletionError = String(localized: "We couldn't confirm that your account was deleted, so you're still signed in. Check your connection and try again.")
            return
        }
        await deps.clearReminders()
        await signOut()
    }

    // MARK: - Biometric Authentication

    /// Check if biometric should be presented on app resume.
    func checkBiometricOnResume() async {
        guard authState == .authenticated else { return }
        let biometric = BiometricService.shared
        guard await biometric.isEnabled, await biometric.isBiometricAvailable() else { return }

        biometricLocked = true
        // Withhold the mirrored session from every out-of-process surface while
        // locked, so a widget / Siri / watch tap can't act as the user until
        // biometric auth succeeds. (Belt-and-suspenders with the background
        // withholding in DailyOKApp.)
        SharedCheckInPublisher.withholdTokens()
        await attemptBiometricUnlock()
    }

    /// Run the biometric prompt; on success, lift the lock and restore the
    /// mirrored session for out-of-process surfaces. Called on resume and from
    /// the lock screen's retry button.
    func attemptBiometricUnlock() async {
        let success = await BiometricService.shared.authenticate()
        biometricLocked = !success
        if success {
            await SharedCheckInPublisher.republishTokensFromSession()
        }
    }

    /// After first successful sign-in, check if we should offer biometric setup.
    func checkBiometricSetupPrompt() async {
        guard await BiometricService.shared.shouldPromptToEnable() else { return }
        showBiometricPrompt = true
    }

    func enableBiometric() async {
        await BiometricService.shared.setEnabled(true)
        showBiometricPrompt = false
    }

    func skipBiometric() async {
        await BiometricService.shared.setSkipped(true)
        showBiometricPrompt = false
    }

    // MARK: - Apple Credential Revocation

    /// Check on launch whether the Apple credential has been revoked.
    private func checkAppleCredentialRevocation() async {
        let isValid = await AuthService.shared.checkAppleCredentialStatus()
        if !isValid {
            await signOut()
            errorMessage = String(localized: "Your Apple ID access was revoked. Please sign in again.")
        }
    }

    /// Listen for the system notification that fires when Apple credential is revoked.
    private func registerForAppleRevocationNotification() {
        appleRevocationObserver = NotificationCenter.default.addObserver(
            forName: ASAuthorizationAppleIDProvider.credentialRevokedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.signOut()
                self?.errorMessage = String(localized: "Your Apple ID access was revoked. Please sign in again.")
            }
        }
    }

    // MARK: - Rate Limiting

    /// Check if auth is currently locked out. Returns true if locked.
    private func isLockedOut() -> Bool {
        if let until = lockoutUntil, until > Date() {
            startLockoutCountdown(until: until)
            return true
        }
        // Clear stale lockout
        if lockoutUntil != nil {
            lockoutUntil = nil
            authLockoutMessage = nil
            authLockoutSecondsRemaining = 0
        }
        return false
    }

    /// Record a failed auth attempt and apply lockout if threshold reached.
    private func recordFailedAttempt() {
        failedAttempts += 1
        let count = failedAttempts

        if count >= 10 {
            let lockout = Date().addingTimeInterval(300) // 5 minutes
            lockoutUntil = lockout
            startLockoutCountdown(until: lockout)
        } else if count >= 5 {
            let lockout = Date().addingTimeInterval(30) // 30 seconds
            lockoutUntil = lockout
            startLockoutCountdown(until: lockout)
        }
    }

    /// Reset failed attempts on successful auth.
    private func resetFailedAttempts() {
        failedAttempts = 0
        lockoutUntil = nil
        authLockoutMessage = nil
        authLockoutSecondsRemaining = 0
        otpVerifyAttempts = 0
        lockoutTimer?.cancel()
    }

    private func startLockoutCountdown(until date: Date) {
        lockoutTimer?.cancel()
        lockoutTimer = Task {
            while !Task.isCancelled {
                let remaining = Int(date.timeIntervalSinceNow)
                if remaining <= 0 {
                    authLockoutMessage = nil
                    authLockoutSecondsRemaining = 0
                    break
                }
                authLockoutSecondsRemaining = remaining
                authLockoutMessage = String(localized: "Too many failed attempts. Try again in \(remaining)s.")
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: - Helpers

    private func clearFormFields() {
        email = ""
        password = ""
        displayName = ""
        phoneNumber = ""
        otpCode = ""
        isAwaitingOTP = false
        resetPasswordMessage = nil
        resetStage = .request
        recoveryCode = ""
        newPassword = ""
    }
}
