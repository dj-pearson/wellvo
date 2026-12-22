import XCTest
@testable import DailyOK

/// The alert email switch in settings, and what the Family tab does with viewer invites.
@MainActor
final class AlertEmailTests: XCTestCase {
    private final class FakeServer {
        var stored: AlertEmailSettings?
        var loadError: Error?
        var saveError: Error?
        var saved: [Bool] = []

        init(_ stored: AlertEmailSettings?) { self.stored = stored }

        var dependencies: AlertEmailDependencies {
            AlertEmailDependencies(
                load: {
                    if let error = self.loadError { throw error }
                    return self.stored
                },
                save: { isOn in
                    if let error = self.saveError { throw error }
                    self.saved.append(isOn)
                    self.stored?.isOn = isOn
                }
            )
        }
    }

    private let offline = URLError(.notConnectedToInternet)

    private func loaded(_ server: FakeServer) async -> AlertEmailViewModel {
        let viewModel = AlertEmailViewModel(dependencies: server.dependencies)
        await viewModel.load()
        return viewModel
    }

    func testShowsTheStoredChoiceAndTheAddress() async {
        let viewModel = await loaded(FakeServer(AlertEmailSettings(isOn: true, address: "ann@example.com")))
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertTrue(viewModel.isOn)
        XCTAssertTrue(viewModel.explanation.contains("ann@example.com"))
    }

    func testAChangeIsSaved() async {
        let server = FakeServer(AlertEmailSettings(isOn: false, address: "ann@example.com"))
        let viewModel = await loaded(server)
        await viewModel.setOn(true)?.value
        XCTAssertEqual(server.saved, [true])
        XCTAssertTrue(viewModel.isOn)
        XCTAssertFalse(viewModel.isSaving)
        XCTAssertNil(viewModel.errorMessage)
    }

    func testAFailedSavePutsTheSwitchBackAndSaysSo() async {
        for wasOn in [false, true] {
            let server = FakeServer(AlertEmailSettings(isOn: wasOn, address: "ann@example.com"))
            let viewModel = await loaded(server)
            server.saveError = offline
            let save = viewModel.setOn(!wasOn)
            XCTAssertEqual(viewModel.isOn, !wasOn, "Moves at once")
            await save?.value
            XCTAssertEqual(viewModel.isOn, wasOn)
            XCTAssertEqual(viewModel.errorMessage?.contains(wasOn ? "still on" : "still off"), true)
            XCTAssertTrue(viewModel.canChange, "Can be tried again")
        }
    }

    func testNoConfirmedAddressIsSaidAndCannotBeTurnedOn() async {
        let server = FakeServer(AlertEmailSettings(isOn: false, address: nil))
        let viewModel = await loaded(server)
        XCTAssertFalse(viewModel.canChange)
        XCTAssertNil(viewModel.setOn(true))
        XCTAssertTrue(viewModel.explanation.contains("no confirmed email address"))

        server.stored?.isOn = true
        await viewModel.load()
        await viewModel.setOn(false)?.value
        XCTAssertEqual(server.saved, [false], "Turning it off still works")
    }

    func testAMissingTableHidesTheSwitch() async {
        let viewModel = await loaded(FakeServer(nil))
        XCTAssertEqual(viewModel.phase, .unavailable)
        XCTAssertTrue(AlertEmailService.isMissingTable(code: "PGRST205"))
        XCTAssertTrue(AlertEmailService.isMissingTable(code: "42P01"))
        XCTAssertFalse(AlertEmailService.isMissingTable(code: "42501"))
        XCTAssertFalse(AlertEmailService.isMissingTable(code: nil))
    }

    func testASettingThatCannotBeReadIsNotShownAsOff() async {
        let server = FakeServer(AlertEmailSettings(isOn: true, address: "ann@example.com"))
        server.loadError = offline
        let viewModel = await loaded(server)
        XCTAssertEqual(viewModel.phase, .failed)
        XCTAssertFalse(viewModel.canChange)

        server.loadError = nil
        await viewModel.load()
        XCTAssertEqual(viewModel.phase, .ready)
        server.loadError = offline
        await viewModel.load()
        XCTAssertEqual(viewModel.phase, .ready, "A failed refresh keeps what was read before")
        XCTAssertTrue(viewModel.isOn)
    }

    func testOnlyAConfirmedAddressCounts() {
        let now = Date()
        XCTAssertEqual(AlertEmailService.confirmedAddress(email: "ann@example.com", confirmedAt: now), "ann@example.com")
        XCTAssertNil(AlertEmailService.confirmedAddress(email: "ann@example.com", confirmedAt: nil))
        XCTAssertNil(AlertEmailService.confirmedAddress(email: "", confirmedAt: now), "Phone accounts have an empty one")
        XCTAssertNil(AlertEmailService.confirmedAddress(email: nil, confirmedAt: now))
    }

    // MARK: - Family tab

    /// "Re-send" under Waiting to Join makes a receiver invite, so a viewer's must not
    /// be listed there. The viewers screen has it.
    func testWaitingToJoinLeavesOutViewersAndClosedInvites() {
        let now = Date()
        func invite(_ name: String, role: String?, usedBy: UUID? = nil, expiresIn: TimeInterval = 60) -> PendingInvite {
            PendingInvite(
                id: UUID(), name: name, phone: nil, role: role, checkinTime: nil, pairingCode: nil,
                createdAt: now, expiresAt: now.addingTimeInterval(expiresIn), usedBy: usedBy
            )
        }
        let waiting = PendingInvite.waitingToCheckIn([
            invite("Mom", role: "receiver"),
            invite("Jo", role: "viewer"),
            invite("Dad", role: nil),
            invite("Used", role: "receiver", usedBy: UUID()),
            invite("Old", role: "receiver", expiresIn: -60),
        ], now: now)
        XCTAssertEqual(waiting.map(\.name), ["Mom", "Dad"])
    }
}
