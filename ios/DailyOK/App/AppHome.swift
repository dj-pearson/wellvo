import Foundation

/// Where a signed-in user belongs: their role, and for an owner who checks in.
struct UserHome: Equatable {
    let role: UserRole
    var familyMode: FamilyMode = .family
}

/// The screen a signed-in user sees. Pure, so every route is unit tested;
/// `ContentView` only draws the result.
enum AppHome: Equatable {
    case acceptInvite(String)
    case acceptAutoJoin
    case enterCode
    case familySetup
    case soloSetup
    case receiver
    case viewer
    case owner
    case solo
    case loadFailed
    case getStarted
    case loading

    /// The order matters. Invites open only once the server has said that there is no
    /// membership, so a stray link can't demote an owner or a viewer. A missing role
    /// never opens the owner's screens.
    static func resolve(
        role: UserRole?,
        familyMode: FamilyMode,
        resolution: AppState.RoleResolution,
        inviteToken: String? = nil,
        hasAutoJoin: Bool = false,
        isEnteringCode: Bool = false,
        isOnboarding: Bool = false,
        isSettingUpSolo: Bool = false
    ) -> AppHome {
        let hasNoFamily = role == nil && resolution == .resolved
        if hasNoFamily, let inviteToken { return .acceptInvite(inviteToken) }
        if hasNoFamily, hasAutoJoin { return .acceptAutoJoin }
        if isEnteringCode { return .enterCode }
        if isOnboarding { return .familySetup }
        // Only someone new, or an owner, can start checking in for themselves.
        if isSettingUpSolo, hasNoFamily || role == .owner { return .soloSetup }
        switch role {
        case .receiver: return .receiver
        case .viewer: return .viewer
        case .owner: return familyMode == .solo ? .solo : .owner
        case nil: break
        }
        switch resolution {
        case .failed: return .loadFailed
        case .resolved: return .getStarted
        case .resolving: return .loading
        }
    }
}
