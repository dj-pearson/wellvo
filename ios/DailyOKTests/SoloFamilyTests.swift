import XCTest
@testable import DailyOK

/// 'For myself': setup, what the home says about alerts, and leaving.
@MainActor
final class SoloFamilyTests: XCTestCase {
    private struct Refused: LocalizedError {
        var errorDescription: String? { "Someone else already checks in to this family" }
    }

    private func family(id: UUID = UUID(), maxViewers: Int = 0) -> Family {
        Family(
            id: id, name: "Sam", ownerId: UUID(), subscriptionTier: .free, subscriptionStatus: .active,
            subscriptionExpiresAt: nil, freeTierExpiresAt: nil, maxReceivers: 1, maxViewers: maxViewers,
            createdAt: Date()
        )
    }

    private func status(
        _ mode: FamilyMode = .solo, viewers: Int = 1, nobody: Bool = false, running: Bool = true
    ) -> FamilyModeStatus {
        FamilyModeStatus(mode: mode, viewerCount: viewers, nobodyToAlert: nobody, checkinsRunning: running)
    }

    private func settings(
        time: String = "09:00:00", alertsOn: Bool = true, paused: Bool = false, type: String = "daily"
    ) throws -> ReceiverSettings {
        let json: [String: Any] = [
            "id": UUID().uuidString, "family_member_id": UUID().uuidString, "checkin_time": time, "timezone": "UTC",
            "grace_period_minutes": 30, "reminder_interval_minutes": 15, "escalation_enabled": alertsOn,
            "mood_tracking_enabled": false, "sms_escalation_enabled": false, "is_active": true,
            "schedule_type": type, "schedule_paused": paused,
        ]
        return try JSONDecoder().decode(ReceiverSettings.self, from: JSONSerialization.data(withJSONObject: json))
    }

    // MARK: - Setup

    private final class FakeSetup {
        var owned: Family?
        var inserted: [String] = []
        var savedNames: [String] = []
        var started: [(familyId: UUID, time: String, timezone: String)] = []
        var startError: Error?
        var answer: FamilyModeStatus
        let made: Family

        init(made: Family, answer: FamilyModeStatus) {
            self.made = made
            self.answer = answer
        }

        var dependencies: SoloSetupDependencies {
            SoloSetupDependencies(
                saveName: { self.savedNames.append($0) },
                findOwnedFamily: { self.owned },
                insertFamily: { name in
                    self.inserted.append(name)
                    return self.made
                },
                startSolo: { familyId, time, timezone in
                    self.started.append((familyId, time, timezone))
                    if let error = self.startError { throw error }
                    return self.answer
                },
                requestNotifications: { false }
            )
        }
    }

    func testSetupMakesASoloFamilyWithTheUsersOwnSchedule() async throws {
        let backend = FakeSetup(made: family(), answer: status(viewers: 0, nobody: true))
        let viewModel = SoloSetupViewModel(currentName: "Sam", dependencies: backend.dependencies)
        viewModel.checkinTime = try XCTUnwrap(CheckinTimeFormat.date(from: "20:15"))

        await viewModel.start()

        XCTAssertEqual(backend.inserted.count, 1)
        XCTAssertEqual(backend.savedNames, [], "They already have a name")
        XCTAssertEqual(backend.started.map(\.familyId), [backend.made.id])
        XCTAssertEqual(backend.started.map(\.time), ["20:15"])
        XCTAssertEqual(backend.started.map(\.timezone), [TimeZone.current.identifier])
        XCTAssertEqual(viewModel.familyId, backend.made.id)
        XCTAssertEqual(viewModel.step, .friend, "Setup asks for a friend next")
    }

    func testAFailedStartStaysPutAndARetryReusesTheFamily() async {
        let backend = FakeSetup(made: family(), answer: status())
        backend.startError = Refused()
        let viewModel = SoloSetupViewModel(currentName: "Sam", dependencies: backend.dependencies)

        await viewModel.start()
        XCTAssertEqual(viewModel.step, .schedule)
        XCTAssertNil(viewModel.familyId)
        XCTAssertEqual(viewModel.errorMessage, "Someone else already checks in to this family")

        backend.startError = nil
        await viewModel.start()
        XCTAssertEqual(viewModel.step, .friend)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(backend.inserted.count, 1, "Never a second family")
    }

    func testAnOwnedFamilyIsReused() async {
        let owned = family()
        let backend = FakeSetup(made: family(), answer: status())
        backend.owned = owned
        let viewModel = SoloSetupViewModel(currentName: "Sam", dependencies: backend.dependencies)
        await viewModel.start()
        XCTAssertEqual(backend.inserted, [])
        XCTAssertEqual(backend.started.map(\.familyId), [owned.id])
    }

    func testAPlaceholderNameIsAskedForAndSavedFirst() async {
        let backend = FakeSetup(made: family(), answer: status())
        let viewModel = SoloSetupViewModel(currentName: "User", dependencies: backend.dependencies)
        XCTAssertTrue(viewModel.asksForName)

        await viewModel.start()
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(backend.started.isEmpty)

        viewModel.name = " Sam "
        await viewModel.start()
        XCTAssertEqual(backend.savedNames, ["Sam"])
        XCTAssertEqual(viewModel.savedName, "Sam")
        XCTAssertEqual(viewModel.step, .friend)
    }

    func testAFamilyTheServerDidNotSwitchIsNotCalledDone() async {
        let backend = FakeSetup(made: family(), answer: status(.family))
        let viewModel = SoloSetupViewModel(currentName: "Sam", dependencies: backend.dependencies)
        await viewModel.start()
        XCTAssertNil(viewModel.familyId)
        XCTAssertEqual(viewModel.step, .schedule)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    // MARK: - Who is alerted

    func testFriendsAreClaimedOnlyWhenEverythingIsKnownAndOn() throws {
        let on = try settings()
        XCTAssertEqual(SoloAlertState.resolve(status: status(viewers: 2), settings: on, openInvites: 0), .friends(2))
        XCTAssertEqual(SoloAlertState.resolve(status: nil, settings: on, openInvites: 0), .unknown)
        XCTAssertEqual(SoloAlertState.resolve(status: status(), settings: nil, openInvites: 0), .unknown)
    }

    func testNobodyIsAlertedWithoutAFriendOrWithAlertsOff() throws {
        let nobody = status(viewers: 0, nobody: true)
        XCTAssertEqual(
            SoloAlertState.resolve(status: nobody, settings: try settings(), openInvites: 0),
            .nobody([.noFriends(invited: false)])
        )
        XCTAssertEqual(
            SoloAlertState.resolve(status: nobody, settings: try settings(), openInvites: 1),
            .nobody([.noFriends(invited: true)])
        )
        // nobody_to_alert is false here: the friend is there, the switch is off.
        XCTAssertEqual(
            SoloAlertState.resolve(status: status(), settings: try settings(alertsOn: false), openInvites: 0),
            .nobody([.alertsOff])
        )
        XCTAssertEqual(
            SoloAlertState.resolve(status: nobody, settings: try settings(alertsOn: false), openInvites: 0),
            .nobody([.noFriends(invited: false), .alertsOff])
        )
    }

    func testNobodyIsAlertedWhileCheckInsDoNotRun() throws {
        let stopped = status(running: false)
        XCTAssertEqual(
            SoloAlertState.resolve(status: stopped, settings: try settings(paused: true), openInvites: 0), .nobody([.paused])
        )
        XCTAssertEqual(
            SoloAlertState.resolve(status: stopped, settings: try settings(), openInvites: 0), .nobody([.notRunning])
        )
    }

    func testEachReasonOpensTheScreenThatFixesIt() {
        XCTAssertEqual(SoloSheet.fixes(for: [.notRunning]), [.settings], "The plan is renewed there")
        XCTAssertEqual(
            SoloSheet.fixes(for: [.noFriends(invited: false), .alertsOff, .paused]), [.friends, .schedule]
        )
    }

    // MARK: - Home

    /// Shared with the fake server's closures.
    private final class HomeScript {
        var isOffline = false
        var saved: [[String: String]] = []
        var cancelledReminders = 0
    }

    private func home(
        _ snapshot: SoloHomeSnapshot, script: HomeScript = HomeScript(), leaveAnswer: FamilyModeStatus? = nil
    ) -> SoloHomeViewModel {
        SoloHomeViewModel(dependencies: SoloHomeDependencies(
            load: {
                if script.isOffline { throw URLError(.notConnectedToInternet) }
                return snapshot
            },
            saveSettings: { settings, updates in
                script.saved.append(updates)
                return settings
            },
            leave: { _ in
                guard let leaveAnswer else { throw URLError(.notConnectedToInternet) }
                return leaveAnswer
            },
            cancelReminder: { script.cancelledReminders += 1 }
        ))
    }

    func testAFailedReloadStopsClaimingThatFriendsAreAlerted() async throws {
        let snapshot = SoloHomeSnapshot(family: family(), status: status(), viewers: nil, settings: try settings())
        let script = HomeScript()
        let viewModel = home(snapshot, script: script)
        XCTAssertNil(viewModel.alertState)
        await viewModel.load()
        XCTAssertEqual(viewModel.alertState, .friends(1))
        script.isOffline = true
        await viewModel.load()
        XCTAssertEqual(viewModel.alertState, .unknown)
        XCTAssertFalse(viewModel.hasLeft)
    }

    func testLoadNoticesThatAnotherPhoneStoppedIt() async throws {
        let script = HomeScript()
        let stopped = SoloHomeSnapshot(family: family(), status: status(.family), viewers: nil, settings: nil)
        let viewModel = home(stopped, script: script)
        await viewModel.load()
        XCTAssertTrue(viewModel.hasLeft)
        XCTAssertEqual(script.cancelledReminders, 1, "This phone must not remind them either")

        let runningScript = HomeScript()
        let running = home(
            SoloHomeSnapshot(family: family(), status: status(), viewers: nil, settings: try settings()),
            script: runningScript
        )
        await running.load()
        XCTAssertFalse(running.hasLeft)
        XCTAssertEqual(runningScript.cancelledReminders, 0)
    }

    func testLeavingCountsOnlyOnceTheServerHasDoneIt() async throws {
        let snapshot = SoloHomeSnapshot(family: family(), status: status(), viewers: nil, settings: try settings())
        let failing = home(snapshot)
        await failing.load()
        await failing.leave()
        XCTAssertFalse(failing.hasLeft)
        XCTAssertNotNil(failing.errorMessage)

        let working = home(snapshot, leaveAnswer: status(.family, viewers: 0))
        await working.load()
        await working.leave()
        XCTAssertTrue(working.hasLeft)
    }

    func testSaveSendsOnlyWhatChanged() async throws {
        let script = HomeScript()
        let snapshot = SoloHomeSnapshot(family: family(), status: status(), viewers: nil, settings: try settings(type: "custom"))
        let viewModel = home(snapshot, script: script)
        await viewModel.load()

        let unchanged = await viewModel.save(time: "09:00", paused: false, alertsOn: true)
        XCTAssertTrue(unchanged)
        XCTAssertEqual(script.saved, [])

        let changed = await viewModel.save(time: "10:30", paused: true, alertsOn: false)
        XCTAssertTrue(changed)
        XCTAssertEqual(script.saved, [[
            "checkin_time": "10:30", "schedule_type": "daily", "schedule_paused": "true", "escalation_enabled": "false",
        ]])
    }

    // MARK: - Leaving

    func testLeavingOnTheFreePlanWarnsThatTheFriendIsRemoved() {
        let warning = SoloText.leaveWarning(friendCount: 1, paidViewers: 0)
        let plain = SoloText.leaveWarning(friendCount: 0, paidViewers: 0)
        XCTAssertNotEqual(warning, plain)
        XCTAssertTrue(warning.contains("will be removed"))
        XCTAssertFalse(plain.contains("removed"))
        XCTAssertFalse(SoloText.leaveWarning(friendCount: 1, paidViewers: 3).contains("removed"), "A paid plan keeps them")
        XCTAssertTrue(SoloText.leaveWarning(friendCount: 5, paidViewers: 3).contains("2 of your friends"))
        XCTAssertTrue(SoloText.leaveWarning(friendCount: nil, paidViewers: 0).contains("will be removed"))
    }

    func testTheTimeSurvivesTheRoundTrip() throws {
        XCTAssertEqual(CheckinTimeFormat.string(from: try XCTUnwrap(CheckinTimeFormat.date(from: "08:05:00"))), "08:05")
        XCTAssertNil(CheckinTimeFormat.date(from: "soon"))
    }
}
