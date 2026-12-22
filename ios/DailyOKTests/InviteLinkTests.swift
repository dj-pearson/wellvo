import XCTest
@testable import DailyOK

/// The invite link is the receiver's first contact with the app. The server
/// used to send `/invite?token=`, which the AASA (`/invite/*`) never matched
/// and the handler read only from the query; it now sends
/// `/invite/<token>?code=…`. Both forms, and the website's
/// `dailyok://invite?token=` button, must yield the token — and nothing else
/// may.
final class InviteLinkTests: XCTestCase {
    private let sampleToken = String(repeating: "ab", count: 32)

    private func token(from url: String) -> String? {
        URLComponents(string: url).flatMap(DailyOKApp.inviteToken(from:))
    }

    func testPathFormFromTheInviteText() {
        XCTAssertEqual(token(from: "https://dailyok.net/invite/\(sampleToken)?code=123456"), sampleToken)
    }

    func testOlderQueryForm() {
        XCTAssertEqual(token(from: "https://dailyok.net/invite?token=\(sampleToken)"), sampleToken)
    }

    func testWebsiteOpenInAppButton() {
        XCTAssertEqual(token(from: "dailyok://invite?token=\(sampleToken)"), sampleToken)
    }

    func testRejectsMalformedTokens() {
        XCTAssertNil(token(from: "https://dailyok.net/invite/not-a-token"))
        XCTAssertNil(token(from: "https://dailyok.net/invite/abc"))
        XCTAssertNil(token(from: "https://dailyok.net/invite"))
    }

    func testViewerInviteLinkOpensLikeAnyOther() {
        XCTAssertEqual(token(from: "https://dailyok.net/invite/\(sampleToken)?code=123456&for=alerts"), sampleToken)
    }

    /// Everyone who joined used to land on the check-in screen, so a friend invited to
    /// get alerts was asked to check in.
    func testJoiningOpensTheHomeForTheRoleTheServerNames() throws {
        XCTAssertEqual(UserRole(joinedAs: "viewer"), .viewer)
        XCTAssertEqual(UserRole(joinedAs: "receiver"), .receiver)
        XCTAssertEqual(UserRole(joinedAs: "owner"), .owner)
        XCTAssertEqual(UserRole(joinedAs: nil), .receiver)

        let answer = Data(#"{"success":true,"role":"viewer","checkin_time":null,"owner_name":"Sam"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(JoinDetailsResponse.self, from: answer).role, "viewer")
        XCTAssertEqual(try JSONDecoder().decode(RedeemCodeResponse.self, from: answer).role, "viewer")
    }

    func testCheckinTimeFromServerDisplaysAsTime() {
        // The server returns Postgres TIME ("08:30:00"); the screens used to
        // parse only "HH:mm" and showed the raw string.
        XCTAssertNotEqual(formatCheckinTimeForDisplay("08:30:00"), "08:30:00")
        XCTAssertEqual(formatCheckinTimeForDisplay("08:30:00"), formatCheckinTimeForDisplay("08:30"))
    }
}
