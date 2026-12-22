import XCTest
@testable import DailyOK

/// "I need help" from the receiver's home screen (TOP-005). The rule under test:
/// only an explicit `alerted: true` from the server may be shown as sent.
@MainActor
final class UrgentRequestTests: XCTestCase {

    /// Stands in for the network and for the work done after a send.
    private final class FakeBackend {
        var result: Result<UrgentSendResult, Error> = .success(UrgentSendResult(alerted: true, checkIn: nil))
        var online = true
        var resolvedFamilyId: UUID?
        var sends: [(familyId: UUID, kind: UrgentRequestKind)] = []
        var recordedSent = 0

        var dependencies: UrgentRequestDependencies {
            UrgentRequestDependencies(
                resolveFamilyId: { self.resolvedFamilyId },
                send: { familyId, kind, _ in
                    self.sends.append((familyId: familyId, kind: kind))
                    return try self.result.get()
                },
                recordSent: { self.recordedSent += 1 },
                isOnline: { self.online }
            )
        }
    }

    private let familyId = UUID()

    private func makeViewModel(_ backend: FakeBackend) -> ReceiverViewModel {
        let viewModel = ReceiverViewModel()
        viewModel.urgentDependencies = backend.dependencies
        viewModel.familyId = familyId
        return viewModel
    }

    private func makeCheckIn(_ responseType: CheckInResponseType) -> CheckIn {
        CheckIn(
            id: UUID(), receiverId: UUID(), familyId: familyId,
            checkedInAt: Date(), source: .app, responseType: responseType
        )
    }

    // MARK: - Success

    func testAlertedRequestIsSent() async {
        let backend = FakeBackend()
        backend.result = .success(UrgentSendResult(alerted: true, checkIn: makeCheckIn(.needHelp)))
        let viewModel = makeViewModel(backend)

        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertEqual(viewModel.urgentState, .sent(.needHelp))
        XCTAssertEqual(backend.sends.count, 1)
        XCTAssertEqual(backend.sends.first?.familyId, familyId)
        XCTAssertEqual(backend.sends.first?.kind, .needHelp)
        XCTAssertEqual(backend.recordedSent, 1)
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertTrue(viewModel.lastResponseWasUrgent)
    }

    func testCallMeIsSentAsCallMe() async {
        let backend = FakeBackend()
        let viewModel = makeViewModel(backend)

        await viewModel.sendUrgentRequest(.callMe)

        XCTAssertEqual(viewModel.urgentState, .sent(.callMe))
        XCTAssertEqual(backend.sends.first?.kind.responseType, .callMe)
    }

    func testRequestIsStillSentAfterAnExistingCheckIn() async {
        let backend = FakeBackend()
        backend.result = .success(UrgentSendResult(alerted: true, checkIn: makeCheckIn(.needHelp)))
        let viewModel = makeViewModel(backend)
        viewModel.hasCheckedInToday = true
        viewModel.lastCheckIn = makeCheckIn(.ok)
        XCTAssertFalse(viewModel.lastResponseWasUrgent)

        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertEqual(backend.sends.count, 1)
        XCTAssertEqual(viewModel.urgentState, .sent(.needHelp))
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertTrue(viewModel.lastResponseWasUrgent)
    }

    func testFamilyIsLookedUpWhenTheScreenHasNotLoadedIt() async {
        let backend = FakeBackend()
        let resolved = UUID()
        backend.resolvedFamilyId = resolved
        let viewModel = makeViewModel(backend)
        viewModel.familyId = nil

        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertEqual(backend.sends.first?.familyId, resolved)
        XCTAssertEqual(viewModel.urgentState, .sent(.needHelp))
    }

    // MARK: - Failure

    private func assertNotSent(
        _ failure: UrgentRequestFailure,
        _ backend: FakeBackend,
        line: UInt = #line
    ) async {
        let viewModel = makeViewModel(backend)
        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertEqual(viewModel.urgentState, .notSent(.needHelp, failure), line: line)
        XCTAssertEqual(backend.recordedSent, 0, line: line)
        XCTAssertFalse(viewModel.hasCheckedInToday, line: line)
        XCTAssertNil(viewModel.lastCheckIn, line: line)
    }

    /// 200 with `alerted: false`: the check-in was stored but nobody was told.
    func testSuccessStatusWithNobodyReachedIsNotSent() async {
        let backend = FakeBackend()
        backend.result = .success(UrgentSendResult(alerted: false, checkIn: makeCheckIn(.needHelp)))
        await assertNotSent(.nobodyReached, backend)
    }

    /// An older server answers 200 without saying whether anyone was alerted.
    func testMissingAlertedFieldIsNotSent() async {
        let backend = FakeBackend()
        backend.result = .success(UrgentSendResult(alerted: nil, checkIn: makeCheckIn(.needHelp)))
        await assertNotSent(.unconfirmed, backend)
    }

    func testServerErrorIsNotSent() async {
        let backend = FakeBackend()
        backend.result = .failure(EdgeFunctionsClient.HTTPError(status: 503, body: "{}"))
        await assertNotSent(.failed, backend)
    }

    func testTimeoutIsUnconfirmed() async {
        let backend = FakeBackend()
        backend.result = .failure(URLError(.timedOut))
        await assertNotSent(.unconfirmed, backend)
        backend.result = .failure(NetworkError.deadlineExceeded)
        await assertNotSent(.unconfirmed, backend)
    }

    func testOfflineIsReportedAsNotReachedYetAndNotQueued() async {
        let backend = FakeBackend()
        backend.online = false
        backend.result = .failure(URLError(.notConnectedToInternet))
        let queuedBefore = OfflineCheckInService.shared.pendingCount
        await assertNotSent(.offline, backend)
        XCTAssertEqual(OfflineCheckInService.shared.pendingCount, queuedBefore)

        // The network monitor can lag behind the radio.
        backend.online = true
        await assertNotSent(.offline, backend)
    }

    func testUnknownFamilyIsNotSent() async {
        let backend = FakeBackend()
        let viewModel = makeViewModel(backend)
        viewModel.familyId = nil

        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertTrue(backend.sends.isEmpty)
        XCTAssertEqual(viewModel.urgentState, .notSent(.needHelp, .failed))
    }

    func testFailureAfterAnExistingCheckInLeavesThatCheckInAlone() async {
        let backend = FakeBackend()
        backend.result = .failure(EdgeFunctionsClient.HTTPError(status: 503, body: "{}"))
        let viewModel = makeViewModel(backend)
        let morning = makeCheckIn(.ok)
        viewModel.hasCheckedInToday = true
        viewModel.lastCheckIn = morning

        await viewModel.sendUrgentRequest(.callMe)

        XCTAssertEqual(viewModel.urgentState, .notSent(.callMe, .failed))
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertEqual(viewModel.lastCheckIn?.id, morning.id)
    }

    func testRetryAfterFailureCanSucceed() async {
        let backend = FakeBackend()
        backend.result = .failure(EdgeFunctionsClient.HTTPError(status: 503, body: "{}"))
        let viewModel = makeViewModel(backend)
        await viewModel.sendUrgentRequest(.needHelp)
        XCTAssertEqual(viewModel.urgentState, .notSent(.needHelp, .failed))

        backend.result = .success(UrgentSendResult(alerted: true, checkIn: nil))
        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertEqual(viewModel.urgentState, .sent(.needHelp))
        XCTAssertEqual(backend.sends.count, 2)
    }

    /// An I'm OK saved offline is newer than the last row loaded from the server.
    func testSavedOfflineCheckInIsNotShownAsARequestForHelp() {
        let viewModel = makeViewModel(FakeBackend())
        viewModel.lastCheckIn = makeCheckIn(.needHelp)
        XCTAssertTrue(viewModel.lastResponseWasUrgent)
        viewModel.checkInSavedOffline = true
        XCTAssertFalse(viewModel.lastResponseWasUrgent)
    }

    func testResetReturnsToTheChoicesButNotWhileSending() {
        let viewModel = makeViewModel(FakeBackend())
        viewModel.urgentState = .notSent(.needHelp, .failed)
        viewModel.resetUrgentRequest()
        XCTAssertEqual(viewModel.urgentState, .idle)

        viewModel.urgentState = .sending(.needHelp)
        viewModel.resetUrgentRequest()
        XCTAssertEqual(viewModel.urgentState, .sending(.needHelp))
    }

    // MARK: - After it was sent

    /// A result that lands after the sheet was closed must not greet the next
    /// tap on "I need help": the new request would look sent without being sent.
    func testOpeningTheSheetDropsAnEarlierSentResult() async {
        let backend = FakeBackend()
        let viewModel = makeViewModel(backend)
        await viewModel.sendUrgentRequest(.needHelp)
        XCTAssertEqual(viewModel.urgentState, .sent(.needHelp))

        viewModel.clearSentRequest()
        XCTAssertEqual(viewModel.urgentState, .idle)

        await viewModel.sendUrgentRequest(.needHelp)
        XCTAssertEqual(backend.sends.count, 2)
    }

    func testSentExpiresOnlyOnceItIsOld() async {
        let viewModel = makeViewModel(FakeBackend())
        await viewModel.sendUrgentRequest(.needHelp)

        let age = ReceiverViewModel.urgentSentDisplaySeconds
        viewModel.clearSentRequest(olderThan: age)
        XCTAssertEqual(viewModel.urgentState, .sent(.needHelp))
        viewModel.clearSentRequest(olderThan: age, now: Date().addingTimeInterval(age + 1))
        XCTAssertEqual(viewModel.urgentState, .idle)
    }

    func testClearingSentKeepsUnfinishedAndFailedRequests() {
        let viewModel = makeViewModel(FakeBackend())
        for state in [UrgentRequestState.sending(.callMe), .notSent(.callMe, .failed)] {
            viewModel.urgentState = state
            viewModel.clearSentRequest()
            XCTAssertEqual(viewModel.urgentState, state)
        }
    }

    /// I'm OK, then help inside the undo window: Undo would now delete the
    /// request for help instead of the check-in.
    func testUndoIsNotOfferedForARequestForHelp() async {
        let backend = FakeBackend()
        backend.result = .success(UrgentSendResult(alerted: true, checkIn: makeCheckIn(.needHelp)))
        let viewModel = makeViewModel(backend)
        viewModel.hasCheckedInToday = true
        viewModel.lastCheckIn = makeCheckIn(.ok)
        viewModel.undoableUntil = Date().addingTimeInterval(60)
        XCTAssertTrue(viewModel.canUndo)

        await viewModel.sendUrgentRequest(.needHelp)

        XCTAssertFalse(viewModel.canUndo)
        await viewModel.undoCheckIn()
        XCTAssertEqual(viewModel.lastCheckIn?.responseType, .needHelp)
        XCTAssertNil(viewModel.actionMessage)
    }

    // MARK: - Request and response

    func testPostUrgentReadsAlertedFromTheServer() async throws {
        defer { EdgeFunctionsClient.testTransport = nil }
        let cases: [(json: String, alerted: Bool?)] = [
            (json: #"{"success":true,"alerted":true}"#, alerted: true),
            (json: #"{"success":true,"alerted":false}"#, alerted: false),
            (json: #"{"success":true}"#, alerted: nil),
            // An unreadable row must not hide that the family was told.
            (json: #"{"success":true,"alerted":true,"checkin":{"id":7}}"#, alerted: true),
        ]
        for testCase in cases {
            let json = testCase.json
            EdgeFunctionsClient.testTransport = { name, _ in
                XCTAssertEqual(name, "process-checkin-response")
                return Data(json.utf8)
            }
            let result = try await CheckInService.postUrgent(body: [:], maxAttempts: 1)
            XCTAssertEqual(result.alerted, testCase.alerted, json)
        }
    }

    // MARK: - Who to call

    private func makeMember(_ role: UserRole, name: String, phone: String?, status: MemberStatus = .active) -> FamilyMember {
        let id = UUID()
        let user = AppUser(
            id: id, email: nil, phone: phone, displayName: name, role: role,
            avatarUrl: nil, timezone: nil, createdAt: Date(), updatedAt: Date(),
            lastSeenAt: nil, lastBatteryLevel: nil, lastAppVersion: nil
        )
        return FamilyMember(
            id: UUID(), familyId: familyId, userId: id, role: role, status: status,
            invitedAt: nil, joinedAt: nil, user: user
        )
    }

    func testContactPrefersTheOwnerThenAViewerWithANumber() {
        let owner = makeMember(.owner, name: "Sam", phone: "(555) 010-0001")
        let ownerWithoutPhone = makeMember(.owner, name: "Sam", phone: nil)
        let viewer = makeMember(.viewer, name: "Alex", phone: "+15550100002")
        let gone = makeMember(.viewer, name: "Pat", phone: "+15550100003", status: .deactivated)
        let me = makeMember(.receiver, name: "Me", phone: "+15550100004")

        let first = UrgentContact.choose(from: [me, viewer, owner], excluding: me.userId)
        XCTAssertEqual(first?.name, "Sam")
        XCTAssertEqual(first?.callURL?.absoluteString, "tel:5550100001")
        XCTAssertEqual(UrgentContact.choose(from: [me, gone, ownerWithoutPhone, viewer], excluding: me.userId)?.name, "Alex")
        XCTAssertNil(UrgentContact.choose(from: [me, gone, ownerWithoutPhone], excluding: me.userId))
    }
}
