import XCTest
@testable import DailyOK

/// When the App Store rating prompt may appear, and when it must not.
@MainActor
final class ReviewPromptServiceTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!
    private let day: TimeInterval = 86_400
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() {
        super.setUp()
        suiteName = "ReviewPromptServiceTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeService(daysLater: Double = 0, version: String = "1.0.0") -> ReviewPromptService {
        let now = start.addingTimeInterval(daysLater * day)
        return ReviewPromptService(defaults: defaults, appVersion: version, now: { now })
    }

    private let streak = ReviewWeek(streakDays: 7, scheduledDays: 7, checkedInDays: 7)
    /// Weekdays only: no seven-day streak, and nothing missed.
    private let cleanWeek = ReviewWeek(streakDays: 1, scheduledDays: 5, checkedInDays: 5)
    private let quietWeek = ReviewWeek(streakDays: 2, scheduledDays: 7, checkedInDays: 4)

    // MARK: - Good moments

    func testAsksAfterAStreak() {
        XCTAssertTrue(makeService().isGoodMoment(for: .owner, weeks: [streak]))
        XCTAssertTrue(makeService().isGoodMoment(for: .owner, weeks: [quietWeek, streak]))
        let onItsOwn = ReviewWeek(streakDays: 7, scheduledDays: 1, checkedInDays: 1)
        XCTAssertTrue(makeService().isGoodMoment(for: .owner, weeks: [onItsOwn]), "Too few days for a clean week")
        let six = ReviewWeek(streakDays: 6, scheduledDays: 7, checkedInDays: 6)
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [six]))
    }

    func testAsksAfterAWeekWithoutAMiss() {
        XCTAssertTrue(makeService().isGoodMoment(for: .owner, weeks: [cleanWeek]))
        let oneShort = ReviewWeek(streakDays: 1, scheduledDays: 5, checkedInDays: 4)
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [oneShort]))
    }

    func testNeedsMoreThanAFirstCheckIn() {
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: []))
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [ReviewWeek()]), "Paused: nothing expected, nothing done")
        let sundaysOnly = ReviewWeek(streakDays: 1, scheduledDays: 1, checkedInDays: 1)
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [sundaysOnly]))
    }

    // MARK: - Bad moments

    func testNeverAfterAMissedCheckIn() {
        var missed = streak
        missed.missed = true
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [missed]))
        XCTAssertFalse(makeService().isGoodMoment(for: .forMyself, weeks: [missed]))

        var other = quietWeek
        other.missed = true
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [streak, other]), "One person's streak doesn't outweigh another's miss")
    }

    func testAMissEarlierInTheWeekIsFoundInTheRequests() {
        func request(_ status: String, step: Int? = 0) -> ReviewEvidence.Request {
            ReviewEvidence.Request(status: status, escalation_step: step)
        }
        XCTAssertTrue(ReviewEvidence.hasMiss([request("checked_in"), request("missed", step: 3)]))
        XCTAssertTrue(ReviewEvidence.hasMiss([request("expired")]), "Nobody answered it")
        XCTAssertTrue(ReviewEvidence.hasMiss([request("checked_in", step: 2)]), "Answered only after someone was alerted")
        XCTAssertTrue(ReviewEvidence.hasMiss([request("checked_in"), request("pending")]),
                      "Alerts are off or were stood down, so it was never marked missed")
        XCTAssertFalse(ReviewEvidence.hasMiss([request("checked_in"), request("checked_in", step: 1), request("checked_in", step: nil)]))
        XCTAssertFalse(ReviewEvidence.hasMiss([]))
    }

    func testNeverAfterARequestForHelp() {
        var help = streak
        help.askedForHelp = true
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [help]))
        XCTAssertFalse(makeService().isGoodMoment(for: .forMyself, weeks: [help]))
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [streak, help]))
    }

    func testEveryKindOfRequestForHelpCountsForAWeek() {
        func checkIn(
            daysAgo: Double, source: CheckInSource = .app, response: CheckInResponseType? = .ok, kid: String? = nil
        ) -> CheckIn {
            CheckIn(
                id: UUID(), receiverId: UUID(), familyId: UUID(), checkedInAt: start.addingTimeInterval(-daysAgo * day),
                source: source, responseType: response, kidResponseType: kid
            )
        }
        for help in [
            checkIn(daysAgo: 6, response: .needHelp),
            checkIn(daysAgo: 6, response: .callMe),
            checkIn(daysAgo: 6, source: .needHelp, response: nil),
            checkIn(daysAgo: 6, source: .callMe, response: nil),
            checkIn(daysAgo: 6, kid: "sos"),
        ] {
            XCTAssertTrue(ReviewWeek.askedForHelp(in: [checkIn(daysAgo: 0), help], now: start))
        }
        XCTAssertFalse(ReviewWeek.askedForHelp(in: [checkIn(daysAgo: 0), checkIn(daysAgo: 1, kid: "can_stay_longer")], now: start))
        XCTAssertFalse(ReviewWeek.askedForHelp(in: [checkIn(daysAgo: 8, response: .needHelp)], now: start))
    }

    /// The server never saw one that didn't get through, so the phone remembers it.
    func testAHelpRequestFromThisPhoneKeepsItQuietForAWeek() {
        makeService().recordTrouble(.helpRequest)
        XCTAssertFalse(makeService(daysLater: 6.9).isGoodMoment(for: .forMyself, weeks: [streak]))
        XCTAssertTrue(makeService(daysLater: 7.1).isGoodMoment(for: .forMyself, weeks: [streak]))
    }

    func testNeverRightAfterAnError() {
        makeService().recordTrouble(.error)
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [streak]))
        XCTAssertFalse(makeService(daysLater: 0.9).isGoodMoment(for: .owner, weeks: [streak]))
        XCTAssertTrue(makeService(daysLater: 1.1).isGoodMoment(for: .owner, weeks: [streak]))
    }

    /// A failed purchase or setting is followed by a visit to the dashboard.
    func testAnErrorOnAnyScreenKeepsItQuiet() {
        let key = "reviewPrompt.quietUntil"
        let real = UserDefaults.standard
        let before = real.object(forKey: key)
        defer { real.set(before, forKey: key) }

        let dashboard = DashboardViewModel()
        let solo = SoloHomeViewModel()
        let auth = AuthViewModel(bootstrap: false)
        let receiver = ReceiverViewModel()
        let store = SubscriptionService.shared
        let storeError = store.errorMessage
        defer { store.errorMessage = storeError }
        let screens: [(String, (String?) -> Void)] = [
            ("dashboard", { dashboard.errorMessage = $0 }),
            ("check-in", { receiver.errorMessage = $0 }),
            ("snooze, undo or mood", { receiver.actionMessage = $0 }),
            ("For myself", { solo.errorMessage = $0 }),
            ("purchase", { store.errorMessage = $0 }),
            ("account", { auth.errorMessage = $0 }),
            ("account deletion", { auth.accountDeletionError = $0 }),
        ]
        for (name, show) in screens {
            real.removeObject(forKey: key)
            show(nil)
            XCTAssertNil(real.object(forKey: key), "\(name): clearing an error is not one")
            show("It didn't work")
            XCTAssertNotNil(real.object(forKey: key), name)
        }
    }

    func testAnErrorDoesNotShortenTheQuietAfterAHelpRequest() {
        makeService().recordTrouble(.helpRequest)
        makeService(daysLater: 1).recordTrouble(.error)
        XCTAssertFalse(makeService(daysLater: 5).isGoodMoment(for: .owner, weeks: [streak]))
    }

    // MARK: - Mid-check-in

    func testNeverAReceiver() {
        for week in [streak, cleanWeek] {
            XCTAssertFalse(makeService().isGoodMoment(for: .receiver, weeks: [week]))
            XCTAssertTrue(makeService().isGoodMoment(for: .forMyself, weeks: [week]), "Same week, but they own the family")
        }
    }

    func testNeverWhileACheckInIsUnfinished() {
        var unfinished = streak
        unfinished.checkInUnfinished = true
        XCTAssertFalse(makeService().isGoodMoment(for: .forMyself, weeks: [unfinished]))
        XCTAssertFalse(makeService().isGoodMoment(for: .owner, weeks: [streak, unfinished]))
    }

    func testACheckInIsFinishedOnlyOnceItIsMadeAndCannotBeUndone() {
        let viewModel = ReceiverViewModel()
        XCTAssertFalse(viewModel.isCheckInFinished, "Not checked in yet")
        viewModel.hasCheckedInToday = true
        XCTAssertTrue(viewModel.isCheckInFinished)

        viewModel.isCheckingIn = true
        XCTAssertFalse(viewModel.isCheckInFinished)
        viewModel.isCheckingIn = false
        viewModel.undoableUntil = Date().addingTimeInterval(60)
        XCTAssertFalse(viewModel.isCheckInFinished, "They have just tapped")
        viewModel.undoableUntil = nil
        viewModel.hasPendingRequest = true
        XCTAssertFalse(viewModel.isCheckInFinished, "The next window has asked")
        viewModel.hasPendingRequest = false
        XCTAssertTrue(viewModel.isCheckInFinished)
    }

    /// Nothing loaded is not a good week.
    func testAScreenThatCouldNotLoadIsNotAGoodMoment() async {
        let receiver = ReceiverViewModel()
        receiver.hasCheckedInToday = true
        XCTAssertFalse(receiver.isGoodReviewMoment(for: .forMyself))
        let confirmed = await DashboardViewModel().confirmReviewMoment()
        XCTAssertFalse(confirmed)
    }

    // MARK: - Throttling

    func testNotEligibleTwiceOnSameVersion() {
        let service = makeService(version: "1.2.0")
        XCTAssertTrue(service.isGoodMoment(for: .owner, weeks: [streak]))
        service.markPrompted()
        XCTAssertFalse(service.isGoodMoment(for: .owner, weeks: [streak]), "Should not ask twice on the same app version")
        XCTAssertFalse(makeService(daysLater: 200, version: "1.2.0").isGoodMoment(for: .owner, weeks: [streak]))
    }

    func testEligibleAgainOnNewVersionAfterWindow() {
        makeService(version: "1.2.0").markPrompted()
        XCTAssertTrue(makeService(daysLater: 200, version: "1.3.0").isGoodMoment(for: .owner, weeks: [streak]))
    }

    func testNotEligibleWithinThrottleWindowEvenOnNewVersion() {
        makeService(version: "1.2.0").markPrompted()
        XCTAssertFalse(makeService(daysLater: 30, version: "1.3.0").isGoodMoment(for: .owner, weeks: [streak]))
        XCTAssertFalse(makeService(daysLater: 121, version: "1.3.0").isGoodMoment(for: .owner, weeks: [streak]))
        XCTAssertTrue(makeService(daysLater: 122, version: "1.3.0").isGoodMoment(for: .owner, weeks: [streak]))
    }
}
