import XCTest
@testable import DailyOK

/// When the "I'm OK" button comes back (TOP-023). The first half mirrors
/// ReceiverCheckInTest.kt, so both apps ask at the same moments.
@MainActor
final class CheckInPromptTests: XCTestCase {

    private let now = Date()
    private func hoursAgo(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    private func request(
        _ createdAt: Date,
        _ status: CheckInRequestStatus = .pending,
        slot: String? = "20:00",
        snoozedUntil: Date? = nil,
        snoozeCount: Int? = nil
    ) -> CheckInRequest {
        CheckInRequest(
            id: UUID(), familyId: UUID(), receiverId: UUID(), requestedBy: UUID(),
            type: .scheduled, status: status, createdAt: createdAt, respondedAt: nil,
            escalationStep: 0, nextEscalationAt: nil,
            snoozedUntil: snoozedUntil, snoozeCount: snoozeCount, slotKey: slot
        )
    }

    private func checkIn(_ at: Date, _ responseType: CheckInResponseType = .ok) -> CheckIn {
        CheckIn(
            id: UUID(), receiverId: UUID(), familyId: UUID(),
            checkedInAt: at, source: .app, responseType: responseType
        )
    }

    // MARK: - The rule

    func testANewerRequestAsksAgain() {
        for slot in ["20:00", nil] {
            let evening = request(hoursAgo(1), slot: slot)
            let prompt = CheckInPrompt(requests: [evening], answeredAt: hoursAgo(3))
            XCTAssertFalse(prompt.isAnswered)
            XCTAssertEqual(prompt.openRequest?.id, evening.id)
        }
    }

    func testAMissedWindowCanStillBeAnswered() {
        let missed = request(hoursAgo(2), .missed)
        let prompt = CheckInPrompt(requests: [missed], answeredAt: hoursAgo(3))
        XCTAssertFalse(prompt.isAnswered)
        XCTAssertEqual(prompt.openRequest?.id, missed.id)
    }

    /// The server would answer with the earlier check-in and leave the request
    /// missed, so the button would never go away.
    func testAMissedDayLevelRequestDoesNotAskAgain() {
        XCTAssertTrue(CheckInPrompt(requests: [request(hoursAgo(2), .missed, slot: nil)], answeredAt: hoursAgo(3)).isAnswered)
    }

    func testARequestNoNewerThanTheAnswerDoesNotAskAgain() {
        XCTAssertTrue(CheckInPrompt(requests: [request(hoursAgo(2))], answeredAt: hoursAgo(1)).isAnswered)
        XCTAssertTrue(CheckInPrompt(requests: [request(hoursAgo(1))], answeredAt: hoursAgo(1)).isAnswered)
        XCTAssertTrue(CheckInPrompt(requests: [], answeredAt: hoursAgo(1)).isAnswered)
    }

    func testAnsweredAndExpiredRequestsDoNotAsk() {
        let closed = [request(hoursAgo(1), .checkedIn), request(hoursAgo(1), .expired)]
        XCTAssertTrue(CheckInPrompt(requests: closed, answeredAt: hoursAgo(3)).isAnswered)
    }

    func testWithNoAnswerTodayTheButtonShowsWithOrWithoutARequest() {
        XCTAssertFalse(CheckInPrompt(requests: [], answeredAt: nil).isAnswered)
        XCTAssertFalse(CheckInPrompt(requests: [request(hoursAgo(1))], answeredAt: nil).isAnswered)
    }

    func testTheNewestRequestDecidesInAnyOrder() {
        let morning = request(hoursAgo(5), slot: "08:00")
        let evening = request(hoursAgo(1))
        for requests in [[morning, evening], [evening, morning]] {
            XCTAssertEqual(CheckInPrompt(requests: requests, answeredAt: hoursAgo(3)).openRequest?.id, evening.id)
        }
    }

    func testTheWindowIsReadFromTheRow() throws {
        func decode(_ slot: String) throws -> CheckInRequest {
            let id = UUID().uuidString
            let json = """
            {"id":"\(id)","family_id":"\(id)","receiver_id":"\(id)","requested_by":"\(id)","type":"scheduled",
             "status":"missed","created_at":"2026-06-10T08:00:00Z","escalation_step":3\(slot)}
            """
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(CheckInRequest.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#","slot_key":"20:00""#).slotKey, "20:00")
        XCTAssertNil(try decode(#","slot_key":null"#).slotKey)
        XCTAssertNil(try decode("").slotKey)
    }

    // MARK: - The home screen

    func testTheNextWindowBringsTheButtonBack() {
        let viewModel = ReceiverViewModel()
        let morning = checkIn(hoursAgo(3))
        viewModel.updateCheckedIn(today: morning, queuedAt: nil, requests: [])
        XCTAssertTrue(viewModel.hasCheckedInToday)

        let evening = request(hoursAgo(1))
        viewModel.updateCheckedIn(today: morning, queuedAt: nil, requests: [evening])

        XCTAssertFalse(viewModel.hasCheckedInToday)
        XCTAssertTrue(viewModel.hasPendingRequest)
        XCTAssertEqual(viewModel.pendingRequestId, evening.id)
        XCTAssertTrue(viewModel.canSnooze)

        viewModel.updateCheckedIn(today: checkIn(now), queuedAt: nil, requests: [])
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertFalse(viewModel.hasPendingRequest)
        XCTAssertNil(viewModel.pendingRequestId)
    }

    func testAMissedWindowShowsTheButtonWithNothingToSnooze() {
        let viewModel = ReceiverViewModel()
        viewModel.updateCheckedIn(today: checkIn(hoursAgo(3)), queuedAt: nil, requests: [request(hoursAgo(1), .missed)])

        XCTAssertFalse(viewModel.hasCheckedInToday)
        XCTAssertFalse(viewModel.hasPendingRequest)
        XCTAssertFalse(viewModel.canSnooze)
    }

    func testASnoozedRequestKeepsTheButtonButNotTheBanner() {
        let viewModel = ReceiverViewModel()
        let snoozed = request(hoursAgo(1), snoozedUntil: now.addingTimeInterval(600), snoozeCount: 1)
        viewModel.updateCheckedIn(today: checkIn(hoursAgo(3)), queuedAt: nil, requests: [snoozed])

        XCTAssertFalse(viewModel.hasCheckedInToday)
        XCTAssertFalse(viewModel.hasPendingRequest)
    }

    func testAQueuedAnswerCountsAndIsShownAsSaved() {
        let viewModel = ReceiverViewModel()
        let evening = request(hoursAgo(1))
        viewModel.updateCheckedIn(today: checkIn(hoursAgo(3)), queuedAt: hoursAgo(0.5), requests: [evening])
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertTrue(viewModel.checkInSavedOffline)

        // One made before the request doesn't answer it.
        viewModel.updateCheckedIn(today: nil, queuedAt: hoursAgo(2), requests: [evening])
        XCTAssertFalse(viewModel.hasCheckedInToday)
        XCTAssertFalse(viewModel.checkInSavedOffline)
    }

    func testLosingTheConnectionKeepsTheOpenRequest() {
        let viewModel = ReceiverViewModel()
        let morning = checkIn(hoursAgo(3))
        viewModel.updateCheckedIn(today: morning, queuedAt: nil, requests: [request(hoursAgo(1))])

        viewModel.updateCheckedIn(today: morning, queuedAt: nil, requests: nil)
        XCTAssertFalse(viewModel.hasCheckedInToday)

        // Answered meanwhile on the widget, Siri or the watch.
        viewModel.updateCheckedIn(today: morning, sharedAt: now, queuedAt: nil, requests: nil)
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertFalse(viewModel.checkInSavedOffline)
    }

    /// Someone who asked for help in the morning is still asked in the evening.
    func testAnUrgentAnswerIsAnAnswerToo() {
        let viewModel = ReceiverViewModel()
        let help = checkIn(hoursAgo(3), .needHelp)
        viewModel.updateCheckedIn(today: help, queuedAt: nil, requests: [request(hoursAgo(4))])
        XCTAssertTrue(viewModel.hasCheckedInToday)
        XCTAssertTrue(viewModel.lastResponseWasUrgent)

        viewModel.updateCheckedIn(today: help, queuedAt: nil, requests: [request(hoursAgo(1))])
        XCTAssertFalse(viewModel.hasCheckedInToday)
    }
}
