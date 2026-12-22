import Foundation
import Supabase
import UIKit

/// Who would see the App Store rating prompt.
enum ReviewAudience {
    case owner
    /// 'For myself': owns the family and is the one who checks in.
    case forMyself
    /// Never asked. Their screen exists to send one answer.
    case receiver
}

/// One person's check-ins over the last seven days, as far as a rating prompt cares.
struct ReviewWeek: Equatable {
    var streakDays = 0
    var scheduledDays = 0
    var checkedInDays = 0
    /// A check-in nobody answered, or not before someone was alerted.
    var missed = false
    /// They asked for help or a call.
    var askedForHelp = false
    /// A check-in is being made, can still be undone, or is waited for.
    var checkInUnfinished = false

    /// Asking for help or a call, from any screen, a text, or kid mode's SOS.
    static func askedForHelp(in history: [CheckIn], now: Date = Date()) -> Bool {
        history.contains { checkIn in
            guard checkIn.checkedInAt >= ReviewWeek.start(now: now) else { return false }
            if let type = checkIn.responseType, type != .ok { return true }
            return checkIn.source == .needHelp || checkIn.source == .callMe
                || checkIn.kidResponseType == KidResponseType.sos.rawValue
        }
    }

    static func start(now: Date = Date()) -> Date {
        now.addingTimeInterval(-7 * 86_400)
    }
}

/// The week's requests, read just before asking. The dashboard loads only the ones
/// still open, so an earlier miss is not on it.
enum ReviewEvidence {
    struct Request: Decodable {
        let status: String
        let escalation_step: Int?
    }

    /// Step 1 reminds the person again; from step 2 someone else has been alerted.
    /// One still pending is waited for, or was missed with alerts off or stood down:
    /// the server never marks those as missed.
    static func hasMiss(_ requests: [Request]) -> Bool {
        requests.contains { request in
            request.status != "checked_in" || (request.escalation_step ?? 0) >= 2
        }
    }

    /// Throws when it can't be read, so the caller doesn't ask. Only the owner may
    /// read every request of a family: for a viewer this comes back empty.
    @MainActor
    static func missedThisWeek(familyId: UUID) async throws -> Bool {
        let requests: [Request] = try await SupabaseService.shared.client
            .from("checkin_requests")
            .select("status, escalation_step")
            .eq("family_id", value: familyId.uuidString)
            .gte("created_at", value: ISO8601DateFormatter().string(from: ReviewWeek.start()))
            .execute()
            .value
        return hasMiss(requests)
    }
}

/// Decides *when* to ask for an App Store rating. The system prompt itself is
/// presented by the views through SwiftUI's `requestReview` environment action.
///
/// Ask only after a good moment: a `streakThreshold`-day streak, or a week in which
/// every scheduled day was answered. Never when anyone in the family missed a
/// check-in, asked for help or is being waited for, and not for a while after an
/// error. A receiver is never asked.
///
/// Apple's guidance, read 2026-12-22:
/// - https://developer.apple.com/documentation/storekit/requesting-app-store-reviews
///   "Make the request at a time that doesn't interrupt what someone is trying to
///   achieve", "Avoid showing a request for a review immediately when a user launches
///   your app", "Avoid requesting a review as the result of a user action". Its sample
///   waits for a pause of a few seconds and asks once per app version.
/// - https://developer.apple.com/documentation/storekit/requestreviewaction
///   At most three prompts in 365 days, and "this method has no effect in apps that
///   you distribute for beta testing using TestFlight".
/// - https://developer.apple.com/design/human-interface-guidelines/ratings-and-reviews
///   "Ask for a rating only after people have demonstrated engagement".
///
/// All state is local (UserDefaults).
@MainActor
final class ReviewPromptService {
    static let shared = ReviewPromptService()

    enum Trouble {
        case error
        /// Also one that did not get through, which the server never sees.
        case helpRequest

        var quietDays: Int {
            switch self {
            case .error: return 1
            case .helpRequest: return 7
            }
        }
    }

    /// How long the screen has to stay calm before the prompt, so that it comes
    /// neither at launch nor as the answer to a tap.
    static let settleSeconds: TimeInterval = 10
    /// The fewest answered days that count as a week without a miss, so that a
    /// one-day-a-week schedule isn't praised after a single check-in.
    static let minimumCleanDays = 3

    private let streakThreshold: Int
    private let minDaysBetweenPrompts: Int

    private let defaults: UserDefaults
    private let appVersion: String
    private let now: () -> Date

    /// 122 days apart is never more than three times in 365.
    init(
        defaults: UserDefaults = .standard,
        appVersion: String = ReviewPromptService.bundleShortVersion(),
        now: @escaping () -> Date = Date.init,
        streakThreshold: Int = 7,
        minDaysBetweenPrompts: Int = 122
    ) {
        self.defaults = defaults
        self.appVersion = appVersion
        self.now = now
        self.streakThreshold = streakThreshold
        self.minDaysBetweenPrompts = minDaysBetweenPrompts
    }

    private enum Key {
        static let lastPromptedDate = "reviewPrompt.lastPromptedDate"
        static let lastPromptedVersion = "reviewPrompt.lastPromptedVersion"
        static let quietUntil = "reviewPrompt.quietUntil"
    }

    // MARK: - The decision

    /// `weeks` has one entry per person who checks in to the family.
    func isGoodMoment(for audience: ReviewAudience, weeks: [ReviewWeek]) -> Bool {
        guard audience != .receiver else { return false }
        guard !weeks.contains(where: { isBad($0) }), weeks.contains(where: { isGood($0) }) else { return false }
        if let quietUntil = defaults.object(forKey: Key.quietUntil) as? Date, now() < quietUntil {
            return false
        }
        return isEligibleToPrompt()
    }

    private func isBad(_ week: ReviewWeek) -> Bool {
        week.missed || week.askedForHelp || week.checkInUnfinished
    }

    private func isGood(_ week: ReviewWeek) -> Bool {
        if week.streakDays >= streakThreshold { return true }
        return week.checkedInDays >= Self.minimumCleanDays && week.checkedInDays >= week.scheduledDays
    }

    /// Something went wrong on this phone: stay quiet for a while.
    func recordTrouble(_ trouble: Trouble) {
        let until = now().addingTimeInterval(Double(trouble.quietDays) * 86_400)
        if let current = defaults.object(forKey: Key.quietUntil) as? Date, current >= until { return }
        defaults.set(until, forKey: Key.quietUntil)
    }

    /// For the `didSet` of an error that a screen shows.
    static func noteError(_ message: String?) {
        if message != nil { shared.recordTrouble(.error) }
    }

    /// Shared throttle: never twice on the same app version, and never within
    /// `minDaysBetweenPrompts` days of the last ask.
    func isEligibleToPrompt() -> Bool {
        if defaults.string(forKey: Key.lastPromptedVersion) == appVersion {
            return false
        }
        if let last = defaults.object(forKey: Key.lastPromptedDate) as? Date {
            let days = Calendar.current.dateComponents([.day], from: last, to: now()).day ?? Int.max
            if days < minDaysBetweenPrompts { return false }
        }
        return true
    }

    /// Record that the system prompt was just requested. Call immediately after
    /// invoking the SwiftUI `requestReview` action so we don't ask again this
    /// version / throttle window.
    func markPrompted() {
        defaults.set(now(), forKey: Key.lastPromptedDate)
        defaults.set(appVersion, forKey: Key.lastPromptedVersion)
    }

    // MARK: - Helpers

    /// The app is in front, with no sheet, alert or pushed page open. Read from UIKit
    /// because a view can't see what the views inside it present.
    static var isScreenClear: Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let root = window?.rootViewController else { return false }
        return !isBusy(root)
    }

    private static func isBusy(_ controller: UIViewController) -> Bool {
        if controller.presentedViewController != nil { return true }
        if let navigation = controller as? UINavigationController, navigation.viewControllers.count > 1 {
            return true
        }
        return controller.children.contains { isBusy($0) }
    }

    nonisolated static func bundleShortVersion() -> String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown"
    }
}
