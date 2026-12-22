import XCTest
@testable import DailyOK

/// "Check on them now" says when it reached nobody (TOP-023). Mirrors
/// UnreachedPromptTest.kt.
@MainActor
final class OnDemandCheckInResultTests: XCTestCase {

    override func tearDown() {
        EdgeFunctionsClient.testTransport = nil
        super.tearDown()
    }

    private func answer(_ body: String) {
        EdgeFunctionsClient.testTransport = { name, _ in
            XCTAssertEqual(name, "on-demand-checkin")
            return Data(body.utf8)
        }
    }

    private func send(_ body: String) async throws -> OnDemandCheckInResult.Delivery {
        answer(body)
        return try await CheckInService.shared.sendOnDemandCheckIn(receiverId: UUID(), familyId: UUID())
    }

    func testOnlyAnAnswerThatSaysSoMeansNobodyWasReached() async throws {
        let phone = try await send(#"{"success":true,"request_id":"q1","device_reached":false}"#)
        XCTAssertEqual(phone, .phoneNotReached)
        let text = try await send(#"{"success":true,"request_id":"q1","device_reached":false,"channel":"sms"}"#)
        XCTAssertEqual(text, .textNotSent)

        for body in [
            #"{"success":true,"request_id":"q1"}"#,
            #"{"success":true,"request_id":"q1","device_reached":true}"#,
            #"{"success":true,"device_reached":true,"channel":"sms"}"#,
            #"{"success":true,"device_reached":null}"#,
            #"{"success":true,"device_reached":{}}"#,
            "", "[]", "not json",
        ] {
            let delivery = try await send(body)
            XCTAssertEqual(delivery, .sent, body)
        }
    }

    func testARequestTheServerRefusedStillThrows() async {
        EdgeFunctionsClient.testTransport = { _, _ in throw EdgeFunctionsClient.HTTPError(status: 403, body: "{}") }
        do {
            _ = try await CheckInService.shared.sendOnDemandCheckIn(receiverId: UUID(), familyId: UUID())
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual((error as? EdgeFunctionsClient.HTTPError)?.status, 403)
        }
    }

    // MARK: - What the owner sees

    func testAPhoneThatWasNotReachedOffersACall() throws {
        let prompt = try XCTUnwrap(UnreachedPrompt(name: "Mom", phone: "+1 (212) 555-0100", delivery: .phoneNotReached))
        XCTAssertEqual(prompt.callURL?.absoluteString, "tel:+12125550100")
        XCTAssertTrue(prompt.title.contains("phone"))
        XCTAssertFalse(prompt.message.contains("contacts"))
    }

    func testSomeoneWhoGetsTextsIsNotSaidToHaveAnUnreachablePhone() throws {
        let prompt = try XCTUnwrap(UnreachedPrompt(name: "Mom", phone: "+12125550100", delivery: .textNotSent))
        XCTAssertNotNil(prompt.callURL)
        XCTAssertFalse((prompt.title + prompt.message).contains("phone"))
    }

    func testWithoutANumberThereIsNoCallButton() throws {
        for phone in [nil, "", "none"] {
            let prompt = try XCTUnwrap(UnreachedPrompt(name: "Mom", phone: phone, delivery: .phoneNotReached))
            XCTAssertNil(prompt.callURL)
            XCTAssertTrue(prompt.message.contains("contacts"))
        }
    }

    func testNothingIsSaidWhenItWasSent() {
        XCTAssertNil(UnreachedPrompt(name: "Mom", phone: nil, delivery: .sent))
    }

    // MARK: - The dashboard

    private func makeDashboard() throws -> (DashboardViewModel, UUID) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let id = UUID()
        let viewModel = DashboardViewModel()
        viewModel.family = try decoder.decode(Family.self, from: Data("""
        {"id":"\(id)","name":"Fam","owner_id":"\(id)","subscription_tier":"free","subscription_status":"active",
         "max_receivers":1,"max_viewers":3,"created_at":"2026-01-01T00:00:00Z"}
        """.utf8))
        viewModel.receiverCards = [
            ReceiverStatusCard(
                id: id, memberId: UUID(), name: "Mom", avatarUrl: nil, phone: "+12125550100",
                status: .pending, streak: 0, hasNotificationsEnabled: true
            ),
        ]
        return (viewModel, id)
    }

    func testTheDashboardSaysWhoWasNotReached() async throws {
        let (viewModel, id) = try makeDashboard()
        answer(#"{"success":true,"device_reached":false}"#)

        let sent = await viewModel.sendOnDemandCheckIn(to: id)

        XCTAssertFalse(sent, "the card must not say it was sent")
        XCTAssertEqual(viewModel.unreachedPrompt, UnreachedPrompt(name: "Mom", phone: "+12125550100", delivery: .phoneNotReached))
        XCTAssertNil(viewModel.errorMessage)
    }

    func testTheDashboardIsUnchangedWhenTheServerDoesNotSay() async throws {
        let (viewModel, id) = try makeDashboard()
        answer(#"{"success":true,"request_id":"q1"}"#)

        let sent = await viewModel.sendOnDemandCheckIn(to: id)

        XCTAssertTrue(sent)
        XCTAssertNil(viewModel.unreachedPrompt)
    }
}
