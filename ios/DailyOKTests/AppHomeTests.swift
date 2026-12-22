import XCTest
@testable import DailyOK

/// Which screen a signed-in user gets. 'For myself' added two routes; every route
/// that existed before must be as it was.
@MainActor
final class AppHomeTests: XCTestCase {
    private typealias Resolution = AppState.RoleResolution
    private let resolutions: [Resolution] = [.resolving, .resolved, .failed]

    /// ContentView's rules before TOP-017, kept here word for word.
    private func before(
        role: UserRole?, resolution: Resolution, token: String?, autoJoin: Bool, code: Bool, onboarding: Bool
    ) -> AppHome {
        if let token, role == nil, resolution == .resolved { return .acceptInvite(token) }
        if autoJoin, role == nil, resolution == .resolved { return .acceptAutoJoin }
        if code { return .enterCode }
        if onboarding { return .familySetup }
        if role == .receiver { return .receiver }
        if role == .viewer { return .viewer }
        if role == .owner { return .owner }
        if resolution == .failed { return .loadFailed }
        if resolution == .resolved { return .getStarted }
        return .loading
    }

    func testEveryRouteWithoutSoloIsUnchanged() {
        let roles: [UserRole?] = [nil, .owner, .receiver, .viewer]
        var checked = 0
        for role in roles {
            for resolution in resolutions {
                for token in [nil, "abc"] as [String?] {
                    for autoJoin in [false, true] {
                        for code in [false, true] {
                            for onboarding in [false, true] {
                                let now = AppHome.resolve(
                                    role: role, familyMode: .family, resolution: resolution, inviteToken: token,
                                    hasAutoJoin: autoJoin, isEnteringCode: code, isOnboarding: onboarding
                                )
                                XCTAssertEqual(now, before(
                                    role: role, resolution: resolution, token: token,
                                    autoJoin: autoJoin, code: code, onboarding: onboarding
                                ))
                                checked += 1
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 4 * 3 * 16)
    }

    func testSoloOwnerGetsTheCheckInHomeAlsoWhenTheLookupFailed() {
        for resolution in resolutions {
            XCTAssertEqual(AppHome.resolve(role: .owner, familyMode: .solo, resolution: resolution), .solo)
        }
    }

    func testModeNeverMovesAReceiverOrAViewer() {
        XCTAssertEqual(AppHome.resolve(role: .receiver, familyMode: .solo, resolution: .resolved), .receiver)
        XCTAssertEqual(AppHome.resolve(role: .viewer, familyMode: .solo, resolution: .resolved), .viewer)
        XCTAssertEqual(AppHome.resolve(role: nil, familyMode: .solo, resolution: .resolved), .getStarted)
    }

    func testSoloSetupOpensForNewPeopleAndOwnersOnly() {
        func home(_ role: UserRole?, _ resolution: Resolution) -> AppHome {
            AppHome.resolve(role: role, familyMode: .family, resolution: resolution, isSettingUpSolo: true)
        }
        XCTAssertEqual(home(nil, .resolved), .soloSetup)
        XCTAssertEqual(home(.owner, .resolved), .soloSetup)
        XCTAssertEqual(home(.receiver, .resolved), .receiver)
        XCTAssertEqual(home(.viewer, .resolved), .viewer)
        XCTAssertEqual(home(nil, .failed), .loadFailed)
    }

    func testSetupStaysOpenOnceTheFamilyIsSolo() {
        XCTAssertEqual(
            AppHome.resolve(role: .owner, familyMode: .solo, resolution: .resolved, isSettingUpSolo: true),
            .soloSetup
        )
    }

    // MARK: - What older builds left on the phone

    func testAnUpgradedPhoneRoutesAsBefore() {
        let cases: [(String, AppHome)] = [("owner", .owner), ("receiver", .receiver), ("viewer", .viewer)]
        for (stored, expected) in cases {
            let userId = UUID()
            let key = "dailyok.cachedRole." + userId.uuidString
            // The value an older build wrote. There is no mode beside it.
            UserDefaults.standard.set(stored, forKey: key)
            defer { UserDefaults.standard.removeObject(forKey: key) }

            let state = AppState()
            state.pendingInviteToken = nil
            guard let role = state.cachedRole(for: userId) else { return XCTFail("\(stored) not read") }
            state.open(UserHome(role: role, familyMode: state.cachedFamilyMode(for: userId)))
            state.roleResolution = .failed

            XCTAssertEqual(state.home, expected)
        }
    }

    func testTheCacheRemembersSoloAndForgetsItWithTheRole() {
        let state = AppState()
        let userId = UUID()
        defer { state.cacheHome(role: nil, familyMode: .family, for: userId) }

        state.cacheHome(role: .owner, familyMode: .solo, for: userId)
        XCTAssertEqual(state.cachedRole(for: userId), .owner)
        XCTAssertEqual(state.cachedFamilyMode(for: userId), .solo)
        XCTAssertEqual(state.cachedFamilyMode(for: UUID()), .family, "Never shared with another account")

        state.cacheHome(role: .viewer, familyMode: .solo, for: userId)
        XCTAssertEqual(state.cachedRole(for: userId), .viewer)
        XCTAssertEqual(state.cachedFamilyMode(for: userId), .family)
    }

    // MARK: - The family row

    private func family(mode: String?) throws -> Family {
        let modeField = mode.map { #","mode":"\#($0)""# } ?? ""
        let json = #"{"id":"\#(UUID().uuidString)","name":"Smith","owner_id":"\#(UUID().uuidString)","subscription_tier":"free","subscription_status":"active","max_receivers":1,"max_viewers":0,"created_at":0\#(modeField)}"#
        return try JSONDecoder().decode(Family.self, from: Data(json.utf8))
    }

    func testFamilyModeDecodesWithAndWithoutTheColumn() throws {
        XCTAssertEqual(try family(mode: "solo").mode, .solo)
        XCTAssertEqual(try family(mode: "family").mode, .family)
        XCTAssertEqual(try family(mode: "something_new").mode, .family)
        XCTAssertNil(try family(mode: nil).mode)
    }
}
