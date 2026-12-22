import XCTest
@testable import DailyOK

/// The people who get alerts: the answers of POST /family-viewers and the screen
/// logic on top of them.
@MainActor
final class FamilyViewersTests: XCTestCase {
    private final class FakeServer {
        var lists: [FamilyViewerList]
        var listError: Error?
        var actionError: Error?
        var invited: [(name: String, phone: String)] = []
        var revoked: [UUID] = []
        var removed: [UUID] = []

        init(_ lists: [FamilyViewerList]) { self.lists = lists }

        /// Each list once, then the last one again.
        private func nextList() throws -> FamilyViewerList {
            if let listError { throw listError }
            return lists.count > 1 ? lists.removeFirst() : lists[0]
        }

        var dependencies: FamilyViewersDependencies {
            FamilyViewersDependencies(
                list: { _ in try self.nextList() },
                invite: { _, name, phone in
                    if let error = self.actionError { throw error }
                    self.invited.append((name, phone))
                    return InviteDetails(phone: phone, message: "Hi", pairingCode: "123456", inviteLink: nil)
                },
                revokeInvite: { _, id in
                    if let error = self.actionError { throw error }
                    self.revoked.append(id)
                },
                remove: { _, id in
                    if let error = self.actionError { throw error }
                    self.removed.append(id)
                }
            )
        }
    }

    private let jo = FamilyViewer(userId: UUID(), name: "Jo")
    private let invite = ViewerInvite(
        id: UUID(), name: "Al", phone: "+15005550110", inviteLink: "https://example.com/i",
        pairingCode: "654321", inviteMessage: "Hi Al"
    )

    private func list(_ viewers: [FamilyViewer] = [], _ invites: [ViewerInvite] = [], full: Bool = false) -> FamilyViewerList {
        FamilyViewerList(maxViewers: 1, full: full, viewers: viewers, invites: invites)
    }

    private func makeViewModel(_ server: FakeServer) -> FamilyViewersViewModel {
        FamilyViewersViewModel(familyId: UUID(), dependencies: server.dependencies)
    }

    func testDecodesTheDocumentedAnswer() throws {
        // Microseconds, as Postgres sends them, which the app's date reader refuses.
        let json = #"""
        {"success":true,"mode":"solo","max_viewers":1,"full":true,
         "viewers":[{"user_id":"11111111-1111-1111-1111-111111111111","name":"Jo","joined_at":"2026-12-22T10:00:00.123456+00:00"}],
         "invites":[{"id":"22222222-2222-2222-2222-222222222222","name":null,"phone":"+15005550110",
           "invite_link":"https://example.com/i","pairing_code":"123456","invite_message":"Hi",
           "created_at":"2026-12-22T10:00:00.123456+00:00","expires_at":"2026-12-29T10:00:00+00:00"}]}
        """#
        let decoded = try JSONDecoder().decode(FamilyViewerList.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.maxViewers, 1)
        XCTAssertTrue(decoded.full)
        XCTAssertEqual(decoded.viewers.map(\.name), ["Jo"])
        XCTAssertEqual(decoded.invites.first?.inviteMessage, "Hi")
    }

    func testInviteHandsTheTextToTheComposerAndReadsTheListAgain() async {
        let server = FakeServer([list(), list([], [invite], full: true)])
        let viewModel = makeViewModel(server)
        await viewModel.load()
        viewModel.name = " Al "
        viewModel.phone = "500 555 0110"
        XCTAssertTrue(viewModel.canInvite)

        await viewModel.sendInvite()

        XCTAssertEqual(server.invited.map(\.name), ["Al"])
        XCTAssertEqual(viewModel.pendingInvite?.message, "Hi")
        XCTAssertEqual(viewModel.list?.invites, [invite])
        XCTAssertEqual(viewModel.name, "")
        XCTAssertFalse(viewModel.canInvite, "The plan is full now")
    }

    func testAFullPlanOffersNoInvite() async {
        let viewModel = makeViewModel(FakeServer([list([jo], full: true)]))
        await viewModel.load()
        viewModel.name = "Al"
        viewModel.phone = "5005550110"
        XCTAssertFalse(viewModel.canInvite)
    }

    func testARefusalShowsTheServersWordsAndKeepsWhatWasTyped() async {
        let server = FakeServer([list(), list([jo], full: true)])
        server.actionError = EdgeFunctionsClient.HTTPError(
            status: 403, body: #"{"error":"Your plan allows one person","reason":"limit_reached"}"#
        )
        let viewModel = makeViewModel(server)
        await viewModel.load()
        viewModel.name = "Al"
        viewModel.phone = "5005550110"
        await viewModel.sendInvite()
        XCTAssertEqual(viewModel.errorMessage, "Your plan allows one person")
        XCTAssertNil(viewModel.pendingInvite)
        XCTAssertEqual(viewModel.name, "Al")
        XCTAssertEqual(viewModel.list?.viewers, [jo], "The list is read again after a refusal")
    }

    func testSendAgainUsesTheSameInvite() async {
        let server = FakeServer([list([], [invite], full: true)])
        let viewModel = makeViewModel(server)
        await viewModel.load()
        viewModel.resend(invite)
        XCTAssertEqual(viewModel.pendingInvite?.message, "Hi Al")
        XCTAssertEqual(viewModel.pendingInvite?.pairingCode, "654321")
        XCTAssertTrue(server.invited.isEmpty)
        viewModel.composerFinished(sent: false)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testRemoveAndRevokeReadTheListAgain() async {
        let server = FakeServer([list([jo], [invite]), list([], [invite]), list()])
        let viewModel = makeViewModel(server)
        await viewModel.load()
        await viewModel.remove(jo)
        XCTAssertEqual(server.removed, [jo.userId])
        XCTAssertEqual(viewModel.list?.viewers, [])
        await viewModel.revoke(invite)
        XCTAssertEqual(server.revoked, [invite.id])
        XCTAssertEqual(viewModel.list?.invites, [])
    }

    func testAListThatCannotBeReadIsNotAnEmptyList() async {
        let server = FakeServer([list([jo])])
        let viewModel = makeViewModel(server)
        await viewModel.load()
        server.listError = URLError(.notConnectedToInternet)
        await viewModel.load()
        XCTAssertNil(viewModel.list)
        XCTAssertNotNil(viewModel.errorMessage)
    }
}
