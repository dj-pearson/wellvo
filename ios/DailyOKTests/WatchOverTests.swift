import XCTest
@testable import DailyOK

/// Someone with a home opens an invite, and sees who they get alerts about (TOP-027).
@MainActor
final class WatchOverTests: XCTestCase {
    private let me = UUID()

    private func preview(_ json: String) throws -> InvitePreview {
        try JSONDecoder().decode(InvitePreview.self, from: Data(json.utf8))
    }

    private var viewerInvite: InvitePreview {
        InvitePreview(role: "viewer", ownerName: "Sam", checkinTime: nil, refusal: nil)
    }

    private func refused(_ reason: String) -> InvitePreview {
        InvitePreview(
            role: "receiver", ownerName: "Sam", checkinTime: "08:00:00",
            refusal: InvitePreview.Refusal(error: "Because \(reason).", reason: reason)
        )
    }

    // MARK: - Accepting an invite

    private final class FakeInvites {
        var answer: Result<InvitePreview, Error>
        var acceptError: Error?
        var previewed: [InviteSource] = []
        var accepted: [InviteSource] = []
        var asked = 0

        init(_ answer: Result<InvitePreview, Error>) { self.answer = answer }

        var dependencies: AcceptInviteDependencies {
            AcceptInviteDependencies(
                preview: { source in
                    self.previewed.append(source)
                    return try self.answer.get()
                },
                accept: { source in
                    if let error = self.acceptError { throw error }
                    self.accepted.append(source)
                },
                askForNotifications: { self.asked += 1 }
            )
        }
    }

    private func http(_ status: Int, _ message: String) -> EdgeFunctionsClient.HTTPError {
        EdgeFunctionsClient.HTTPError(status: status, body: #"{"error":"\#(message)"}"#)
    }

    func testALinkAsksFirstAndJoinsOnlyWhenAccepted() async {
        let server = FakeInvites(.success(viewerInvite))
        let viewModel = AcceptInviteViewModel(dependencies: server.dependencies)
        await viewModel.openLink("ab")
        XCTAssertEqual(viewModel.step, .ask(viewerInvite))
        XCTAssertTrue(viewModel.isShowing)
        XCTAssertEqual(server.accepted, [])

        await viewModel.accept()
        XCTAssertEqual(viewModel.step, .joined(viewerInvite))
        XCTAssertEqual(server.accepted, [.link("ab")])
        XCTAssertEqual(server.asked, 1, "An alert is a notification")
    }

    func testNotNowJoinsNothing() async {
        let server = FakeInvites(.success(viewerInvite))
        let viewModel = AcceptInviteViewModel(dependencies: server.dependencies)
        await viewModel.openLink("ab")
        viewModel.close()
        await viewModel.accept()
        await viewModel.retry()
        XCTAssertEqual(viewModel.step, .closed)
        XCTAssertEqual(server.accepted, [])
        XCTAssertEqual(server.previewed.count, 1)
    }

    func testACodeAsksTooAndKeepsWhatWasTypedWhenItIsWrong() async {
        let server = FakeInvites(.failure(http(400, "Wrong code")))
        let viewModel = AcceptInviteViewModel(dependencies: server.dependencies)
        viewModel.enterCode()
        viewModel.code = "12345"
        await viewModel.submitCode()
        XCTAssertEqual(server.previewed, [], "Five digits are not sent")

        viewModel.code = "123456"
        await viewModel.submitCode()
        XCTAssertEqual(viewModel.step, .enterCode)
        XCTAssertEqual(viewModel.errorMessage, "Wrong code")
        XCTAssertEqual(viewModel.code, "123456")

        server.answer = .success(viewerInvite)
        await viewModel.submitCode()
        XCTAssertEqual(viewModel.step, .ask(viewerInvite))
        XCTAssertNil(viewModel.errorMessage)
        await viewModel.accept()
        XCTAssertEqual(server.accepted, [.code("123456")])
    }

    func testAnInviteToCheckInIsRefusedWithTheReason() async {
        let server = FakeInvites(.success(refused("already_checks_in")))
        let viewModel = AcceptInviteViewModel(dependencies: server.dependencies)
        let expected = InviteStep.stopped(message: "Because already_checks_in.", canRetry: false)
        await viewModel.openLink("ab")
        XCTAssertEqual(viewModel.step, expected)
        viewModel.enterCode()
        viewModel.code = "123456"
        await viewModel.submitCode()
        XCTAssertEqual(viewModel.step, expected)
        await viewModel.accept()
        XCTAssertEqual(server.accepted, [])
    }

    func testTheLinkToTheirOwnFamilyOnlyOpensTheApp() {
        let mine = refused("already_member")
        XCTAssertEqual(InviteStep.after(mine, from: .link("ab")), .closed)
        XCTAssertEqual(
            InviteStep.after(mine, from: .code("123456")),
            .stopped(message: "Because already_member.", canRetry: false)
        )
    }

    func testAnInviteOfAnUnknownKindIsNotAccepted() throws {
        let unknown = try preview(#"{"role":"nurse"}"#)
        guard case .stopped = InviteStep.after(unknown, from: .link("ab")) else { return XCTFail("asked anyway") }
    }

    func testFailuresCanBeTriedAgainUnlessTheServerSaidNo() async {
        func stepAfter(_ error: Error) async -> InviteStep {
            let viewModel = AcceptInviteViewModel(dependencies: FakeInvites(.failure(error)).dependencies)
            await viewModel.openLink("ab")
            return viewModel.step
        }
        let expired = await stepAfter(http(400, "This link has expired"))
        XCTAssertEqual(expired, .stopped(message: "This link has expired", canRetry: false))
        for error in [http(404, "Not found"), http(503, "Busy"), URLError(.notConnectedToInternet)] as [Error] {
            guard case .stopped(let message, let canRetry) = await stepAfter(error) else { return XCTFail("no message") }
            XCTAssertTrue(canRetry)
            XCTAssertNotEqual(message, "Not found")
        }
    }

    func testARefusalWhileJoiningEndsItAndAnEarlierJoinCounts() async {
        func stepAfter(_ status: Int) async -> (InviteStep, String?) {
            let server = FakeInvites(.success(viewerInvite))
            server.acceptError = http(status, "Full")
            let viewModel = AcceptInviteViewModel(dependencies: server.dependencies)
            await viewModel.openLink("ab")
            await viewModel.accept()
            return (viewModel.step, viewModel.errorMessage)
        }
        let full = await stepAfter(403)
        XCTAssertEqual(full.0, .stopped(message: "Full", canRetry: false))
        let already = await stepAfter(409)
        XCTAssertEqual(already.0, .joined(viewerInvite))
        let broken = await stepAfter(500)
        XCTAssertEqual(broken.0, .ask(viewerInvite))
        XCTAssertNotNil(broken.1)
    }

    /// A link used to be dropped for anyone with a home.
    func testALinkIsAskedAboutOverAHomeAndOtherwiseLeftToTheJoinScreens() {
        for role in UserRole.allCases {
            XCTAssertEqual(InviteStep.linkToAsk(role: role, resolution: .resolved, token: "ab"), "ab")
            XCTAssertEqual(InviteStep.linkToAsk(role: role, resolution: .failed, token: "ab"), "ab")
            XCTAssertNil(InviteStep.linkToAsk(role: role, resolution: .resolving, token: "ab"))
            // The home under the question stays the same.
            let home = AppHome.resolve(role: role, familyMode: .solo, resolution: .resolved)
            XCTAssertEqual(AppHome.resolve(role: role, familyMode: .solo, resolution: .resolved, inviteToken: "ab"), home)
        }
        XCTAssertNil(InviteStep.linkToAsk(role: nil, resolution: .resolved, token: "ab"))
        XCTAssertNil(InviteStep.linkToAsk(role: .owner, resolution: .resolved, token: nil))
    }

    func testDecodesTheServersAnswer() throws {
        let invite = try preview(#"{"role":"receiver","owner_name":"Sam","checkin_time":"08:00:00","refusal":{"error":"No","reason":"already_checks_in"}}"#)
        XCTAssertEqual(invite.refusal, InvitePreview.Refusal(error: "No", reason: "already_checks_in"))
        XCTAssertFalse(invite.isViewer)
        XCTAssertTrue(InviteText.body(invite).contains(formatCheckinTimeForDisplay("08:00")))
        let viewer = try preview(#"{"role":"viewer","owner_name":null,"checkin_time":null}"#)
        XCTAssertNil(viewer.refusal)
        XCTAssertTrue(viewer.isViewer)
        XCTAssertFalse(InviteText.title(viewer).hasPrefix(" "), "There is a word for a missing name")
    }

    // MARK: - Who they watch over

    private func family(_ id: UUID, owner: UUID, mode: FamilyMode?) -> Family {
        Family(
            id: id, name: "Family", ownerId: owner, subscriptionTier: .free, subscriptionStatus: .active,
            subscriptionExpiresAt: nil, freeTierExpiresAt: nil, maxReceivers: 1, maxViewers: 1,
            createdAt: Date(), mode: mode
        )
    }

    private func member(_ family: UUID, _ user: UUID, _ role: UserRole, name: String = "", status: MemberStatus = .active) -> FamilyMember {
        let account = AppUser(
            id: user, email: nil, phone: "+15005550120", displayName: name, role: role, avatarUrl: nil,
            timezone: nil, createdAt: Date(), updatedAt: Date(), lastSeenAt: nil, lastBatteryLevel: nil, lastAppVersion: nil
        )
        return FamilyMember(
            id: UUID(), familyId: family, userId: user, role: role, status: status,
            invitedAt: nil, joinedAt: nil, user: account
        )
    }

    func testReceiversAreWatchedAndTheOwnerWhereTheyCheckInForThemselves() {
        let (a, s, sam, mom, sol) = (UUID(), UUID(), UUID(), UUID(), UUID())
        let people = WatchOver.people(
            me: me,
            families: [family(a, owner: sam, mode: nil), family(s, owner: sol, mode: .solo)],
            members: [
                member(a, sam, .owner, name: "Sam"), member(a, mom, .receiver, name: "Mom"),
                member(a, UUID(), .receiver, name: "Gone", status: .deactivated),
                member(a, me, .viewer, name: "Me"), member(a, UUID(), .viewer, name: "Other"),
                member(s, sol, .owner), member(s, me, .viewer),
            ]
        )
        XCTAssertEqual(people.map(\.userId), [sol, mom])
        XCTAssertEqual(people.map(\.name), ["Family", "Mom"], "The family's name stands in for a missing one")
        XCTAssertEqual(people.last?.phone, "+15005550120")
    }

    func testTheFamilyShownIsTheOneTheyCheckInTo() {
        let watched = member(UUID(), me, .viewer), later = member(UUID(), me, .viewer), checksIn = member(UUID(), me, .receiver)
        XCTAssertEqual(WatchOver.homeMembership([watched, checksIn])?.id, checksIn.id)
        XCTAssertEqual(WatchOver.homeMembership([watched, later])?.id, watched.id)
        XCTAssertNil(WatchOver.homeMembership([]))
    }

    // MARK: - A tapped alert

    func testOnlyAnAlertAboutSomeoneOpensThem() {
        let id = UUID()
        func tap(_ type: String?, _ receiver: String? = nil) -> AlertTap? {
            var userInfo: [AnyHashable: Any] = ["receiver_id": receiver ?? id.uuidString.lowercased()]
            userInfo["type"] = type
            return AlertTap(userInfo: userInfo)
        }
        XCTAssertEqual(tap("viewer_alert"), AlertTap(receiverId: id, isForViewers: true))
        for type in ["owner_alert", "need_help", "call_me", "geofence_alert", "low_battery_alert"] {
            XCTAssertEqual(tap(type), AlertTap(receiverId: id, isForViewers: false), type)
        }
        XCTAssertEqual(
            AlertTap(userInfo: ["type": "need_help", "receiver_id": id.uuidString, "recipient_role": "viewer"]),
            AlertTap(receiverId: id, isForViewers: true)
        )
        // Their own check-in, or nobody.
        XCTAssertNil(tap("scheduled"))
        XCTAssertNil(tap("nobody_alerted"))
        XCTAssertNil(tap(nil))
        XCTAssertNil(tap("viewer_alert", "not-an-id"))
        XCTAssertNil(AlertTap(userInfo: ["type": "viewer_alert"]))
    }

    private struct Offline: Error {}

    private func watched(_ name: String) -> WatchedPerson {
        WatchedPerson(userId: UUID(), familyId: UUID(), name: name, familyName: "Family", phone: nil)
    }

    func testAnAlertOpensThePersonItIsAboutFirst() async {
        let mom = watched("Mom"), sol = watched("Sol"), date = Date()
        let viewModel = WatchOverViewModel(dependencies: WatchOverDependencies(
            people: { [mom, sol] },
            lastCheckIn: { person in
                if person == mom { throw Offline() }
                return date
            }
        ))
        await viewModel.open(AlertTap(receiverId: sol.userId, isForViewers: true), role: .owner)
        XCTAssertTrue(viewModel.isAlertOpen)
        XCTAssertEqual(viewModel.ordered, [sol, mom])
        XCTAssertEqual(viewModel.alertAbout, sol.userId)
        XCTAssertEqual(viewModel.lastCheckIns, [sol.id: .at(date)], "A failed lookup is not 'never'")

        viewModel.close()
        XCTAssertFalse(viewModel.isAlertOpen)
        XCTAssertNil(viewModel.alertAbout)
    }

    func testAnAlertAboutTheirOwnFamilyLeavesTheHome() async {
        let mom = watched("Mom")
        let viewModel = WatchOverViewModel(dependencies: WatchOverDependencies(people: { [mom] }, lastCheckIn: { _ in nil }))
        await viewModel.open(AlertTap(receiverId: UUID(), isForViewers: false), role: .owner)
        XCTAssertFalse(viewModel.isAlertOpen)
        XCTAssertNil(viewModel.people)
    }

    func testAnAlertThatCannotBeLookedUpOffersARetry() async {
        var isOffline = true
        let mom = watched("Mom")
        let viewModel = WatchOverViewModel(dependencies: WatchOverDependencies(
            people: {
                if isOffline { throw Offline() }
                return [mom]
            },
            lastCheckIn: { _ in nil }
        ))
        let tap = AlertTap(receiverId: mom.userId, isForViewers: false)
        await viewModel.open(tap, role: .owner)
        XCTAssertFalse(viewModel.isAlertOpen, "It may be about their own family, which the home shows")

        await viewModel.open(AlertTap(receiverId: mom.userId, isForViewers: true), role: .owner)
        XCTAssertTrue(viewModel.isAlertOpen)
        XCTAssertTrue(viewModel.failed)

        isOffline = false
        await viewModel.load()
        XCTAssertFalse(viewModel.failed)
        XCTAssertEqual(viewModel.alertAbout, mom.userId)
        XCTAssertEqual(viewModel.lastCheckIns, [mom.id: .never])
        XCTAssertTrue(tap.opensWhenUnknown(role: .viewer))
    }
}
