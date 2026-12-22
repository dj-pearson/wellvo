import SwiftUI

@MainActor
final class AppState: ObservableObject {
    /// An invite link's token waiting to be redeemed. Persisted: the receiver
    /// usually taps the link, then has to sign in (and may leave the app to read
    /// the SMS code) — a token held only in memory was lost if iOS killed the
    /// app in between, and they landed with no family.
    @Published var pendingInviteToken: String? {
        didSet { UserDefaults.standard.set(pendingInviteToken, forKey: Self.pendingInviteTokenKey) }
    }
    @Published var pendingAutoJoin: AutoJoinResult?
    @Published var currentUserRole: UserRole?
    /// Who checks in to an owner's family. Means nothing for the other roles.
    @Published var familyMode: FamilyMode = .family

    /// Where launch routing stands on `currentUserRole`.
    ///
    /// `nil` role used to mean both "still loading / lookup failed" and "no
    /// family yet", and both fell through to the owner's tabs — so a receiver
    /// who opened the app offline saw owner screens. ContentView now only treats
    /// a nil role as "new here" once the lookup has actually `.resolved`.
    enum RoleResolution: Equatable {
        case resolving
        case resolved
        case failed
    }
    @Published var roleResolution: RoleResolution = .resolving
    @Published var selectedTab: AppTab = .dashboard
    @Published var isOnboarding: Bool = false
    /// 'For myself' setup is open.
    @Published var isSettingUpSolo: Bool = false
    @Published var showPairingCodeEntry: Bool = false

    /// Set when the launch/resume pin probe finds a genuine certificate
    /// mismatch (a device-trusted but un-pinned CA — possible MITM). Drives a
    /// blocking overlay; transient "couldn't evaluate" states never set this.
    @Published var secureConnectionFailed: Bool = false

    /// Covers the UI while the app is leaving the foreground, when the user
    /// relies on biometric lock.
    ///
    /// iOS captures the App Switcher snapshot during the `.inactive` window and
    /// keeps it on disk. Raising the biometric lock only on resume meant that
    /// snapshot was taken of the live dashboard, so anyone holding the phone
    /// could read a relative's status, location and care notes from the switcher
    /// card without ever passing Face ID — the one thing the lock is for.
    ///
    /// Deliberately separate from `AuthViewModel.biometricLocked`: this only
    /// obscures pixels. Raising the real lock here would re-enter the unlock
    /// prompt on every transient interruption, including the Face ID sheet's own.
    @Published var privacyCoverActive: Bool = false

    /// Result of a deep link that performed an ACTION rather than navigation —
    /// today, the escalation Live Activity's "Stand down" button.
    ///
    /// It used to only log. The owner taps Stand down on an overdue relative,
    /// the app opens, nothing visible happens, and if the call failed the
    /// escalation is still running while they believe they cancelled it. An
    /// action taken on someone's behalf has to report whether it happened.
    @Published var deepLinkOutcome: DeepLinkOutcome?

    struct DeepLinkOutcome: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let message: String
        let isFailure: Bool
    }

    /// Non-essential haptics (selection, light, medium). Outcome haptics
    /// (success/warning/error) always fire so users don't miss a failure.
    @Published var hapticsEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: "dailyok.haptics.enabled") }
    }

    init() {
        let stored = UserDefaults.standard.object(forKey: "dailyok.haptics.enabled") as? Bool
        self.hapticsEnabled = stored ?? true
        self.pendingInviteToken = UserDefaults.standard.string(forKey: Self.pendingInviteTokenKey)
    }

    private static let pendingInviteTokenKey = "dailyok.pendingInviteToken"
    private static let cachedRoleKeyPrefix = "dailyok.cachedRole."

    /// The last role this user was routed with on this device, so a launch with
    /// no network still opens the right app (a receiver's check-in button, not
    /// an owner dashboard). Keyed per user so a sign-in as someone else never
    /// inherits it.
    func cachedRole(for userId: UUID) -> UserRole? {
        UserDefaults.standard.string(forKey: Self.cachedRoleKeyPrefix + userId.uuidString)
            .flatMap(UserRole.init(rawValue:))
    }

    func cacheRole(_ role: UserRole?, for userId: UUID) {
        let key = Self.cachedRoleKeyPrefix + userId.uuidString
        if let role {
            UserDefaults.standard.set(role.rawValue, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Its own key: the cached role keeps the values older builds wrote and read.
    private static let cachedFamilyModeKeyPrefix = "dailyok.cachedFamilyMode."

    /// `.family` when nothing was cached, so an owner who upgrades keeps their tabs.
    func cachedFamilyMode(for userId: UUID) -> FamilyMode {
        UserDefaults.standard.string(forKey: Self.cachedFamilyModeKeyPrefix + userId.uuidString)
            .flatMap(FamilyMode.init(rawValue:)) ?? .family
    }

    /// Caches both, so an old "solo" can't outlive a change of role.
    func cacheHome(role: UserRole?, familyMode: FamilyMode, for userId: UUID) {
        cacheRole(role, for: userId)
        let key = Self.cachedFamilyModeKeyPrefix + userId.uuidString
        if role == .owner {
            UserDefaults.standard.set(familyMode.rawValue, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Mode first, so that a solo user never passes through the owner's tabs.
    func open(_ home: UserHome) {
        familyMode = home.familyMode
        currentUserRole = home.role
    }

    /// The screen for a signed-in user.
    var home: AppHome {
        AppHome.resolve(
            role: currentUserRole,
            familyMode: familyMode,
            resolution: roleResolution,
            inviteToken: pendingInviteToken,
            hasAutoJoin: pendingAutoJoin != nil,
            isEnteringCode: showPairingCodeEntry,
            isOnboarding: isOnboarding,
            isSettingUpSolo: isSettingUpSolo
        )
    }

    enum AppTab: Int, CaseIterable {
        case dashboard = 0
        case history = 1
        case family = 2
        case settings = 3
    }
}
