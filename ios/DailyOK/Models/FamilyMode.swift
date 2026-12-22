import Foundation

/// Who checks in to a family: someone else ('For someone else'), or its owner
/// ('For myself', "solo"). The owner's role is `.owner` in both.
enum FamilyMode: String, Codable {
    case family
    case solo

    // Forgiving decode: a mode this build doesn't know must not throw the whole
    // `Family` decode. Unknown opens the owner tabs, as before modes existed.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = FamilyMode(rawValue: raw) ?? .family
    }
}

/// The answer of `set_family_mode` and `family_mode_status` (migration 00065).
struct FamilyModeStatus: Decodable, Equatable {
    let mode: FamilyMode
    let viewerCount: Int
    /// Solo with no friend who has joined. Says nothing about the alerts switch,
    /// so use `SoloAlertState` to decide what to tell the user.
    let nobodyToAlert: Bool
    /// False when paused, or when the plan ended.
    let checkinsRunning: Bool

    enum CodingKeys: String, CodingKey {
        case mode
        case viewerCount = "viewer_count"
        case nobodyToAlert = "nobody_to_alert"
        case checkinsRunning = "checkins_running"
    }
}

/// Whether a missed check-in would be told to anyone, for a solo user.
enum SoloAlertState: Equatable {
    enum Reason: Equatable {
        case noFriends(invited: Bool)
        case alertsOff
        case paused
        case notRunning
    }

    /// It could not be checked. Never shown as "your friends will be told".
    case unknown
    case friends(Int)
    case nobody([Reason])

    static func resolve(status: FamilyModeStatus?, settings: ReceiverSettings?, openInvites: Int) -> SoloAlertState {
        var reasons: [Reason] = []
        if let status, status.nobodyToAlert || status.viewerCount == 0 {
            reasons.append(.noFriends(invited: openInvites > 0))
        }
        if settings?.escalationEnabled == false {
            reasons.append(.alertsOff)
        }
        // No prompt goes out, so no check-in counts as missed.
        if settings?.schedulePaused == true {
            reasons.append(.paused)
        } else if status?.checkinsRunning == false {
            reasons.append(.notRunning)
        }
        if !reasons.isEmpty { return .nobody(reasons) }
        guard let status, settings != nil else { return .unknown }
        return .friends(status.viewerCount)
    }

    var title: String {
        switch self {
        case .unknown:
            return String(localized: "We couldn't check who will be alerted", comment: "For myself: alert status unknown")
        case .friends(let count):
            return count == 1
                ? String(localized: "If you miss a check-in, we'll alert your friend.", comment: "For myself: one friend gets alerts")
                : String(localized: "If you miss a check-in, we'll alert your \(count) friends.", comment: "For myself: several friends get alerts")
        case .nobody:
            return String(localized: "Nobody will be alerted if you miss a check-in", comment: "For myself: warning title")
        }
    }

    /// Why, and what to do about it. nil when there is nothing to fix.
    var detail: String? {
        switch self {
        case .unknown:
            return String(localized: "Check your connection. We'll look again when you come back to the app.", comment: "For myself: alert status unknown")
        case .friends:
            return nil
        case .nobody(let reasons):
            return reasons.map(\.text).joined(separator: " ")
        }
    }
}

extension SoloAlertState.Reason {
    var text: String {
        switch self {
        case .noFriends(let invited):
            return invited
                ? String(localized: "Your friend hasn't accepted the invite yet.", comment: "For myself: why nobody is alerted")
                : String(localized: "You haven't added a friend yet.", comment: "For myself: why nobody is alerted")
        case .alertsOff:
            return String(localized: "You turned alerts off.", comment: "For myself: why nobody is alerted")
        case .paused:
            return String(localized: "Your check-ins are paused.", comment: "For myself: why nobody is alerted")
        case .notRunning:
            return String(localized: "Your check-ins aren't running. Your plan may have ended.", comment: "For myself: why nobody is alerted")
        }
    }
}

/// Text for the 'For myself' screens.
enum SoloText {
    static func schedule(_ settings: ReceiverSettings) -> String {
        if settings.schedulePaused {
            return String(localized: "Paused", comment: "For myself: check-ins are paused")
        }
        let time = formatCheckinTimeForDisplay(settings.checkinTime)
        switch settings.scheduleType {
        case .daily:
            return String(localized: "Every day at \(time)", comment: "For myself: the schedule")
        case .weekdayWeekend:
            let weekend = formatCheckinTimeForDisplay(settings.weekendCheckinTime ?? settings.checkinTime)
            return String(localized: "Weekdays at \(time), weekends at \(weekend)", comment: "For myself: the schedule")
        case .custom:
            return String(localized: "Custom schedule", comment: "For myself: the schedule")
        }
    }

    /// What stopping costs. `paidViewers` is `Family.maxViewers`: the free friend is
    /// not in it, because the server gives that one to solo families only and removes
    /// it on leaving. nil `friendCount` means it is not known.
    static func leaveWarning(friendCount: Int?, paidViewers: Int) -> String {
        let base = String(localized: "Your daily check-ins will stop, and nobody will be alerted about you.", comment: "Leaving For myself")
        let allowed = max(0, paidViewers)
        let consequence: String
        if let friendCount {
            let removed = friendCount - allowed
            if removed <= 0 { return base }
            if allowed == 0 {
                consequence = removed == 1
                    ? String(localized: "The free plan includes a friend only while you check in for yourself, so your friend will be removed. If you come back, you'll need to invite them again.", comment: "Leaving For myself on the free plan, one friend")
                    : String(localized: "Your plan includes friends only while you check in for yourself, so all \(removed) will be removed. If you come back, you'll need to invite them again.", comment: "Leaving For myself on the free plan, several friends")
            } else {
                consequence = String(localized: "Your plan allows \(allowed) people to get alerts, so \(removed) of your friends will be removed. If you come back, you'll need to invite them again.", comment: "Leaving For myself with more friends than the plan allows")
            }
        } else if allowed == 0 {
            consequence = String(localized: "On the free plan, a friend you added will be removed. If you come back, you'll need to invite them again.", comment: "Leaving For myself on the free plan, friends unknown")
        } else {
            return base
        }
        return base + " " + consequence
    }

    static func failure(_ error: Error) -> String {
        if OfflineCheckInService.isConnectivityError(error) {
            return String(localized: "We couldn't reach Daily OK. Check your connection and try again.", comment: "For myself: a request failed offline")
        }
        if error is EdgeFunctionsClient.HTTPError {
            return edgeErrorMessage(error, fallback: String(localized: "Something went wrong. Please try again.", comment: "A server error without its own explanation"))
        }
        let message = error.localizedDescription
        // The database function is not there yet: PostgREST names it.
        if message.contains("set_family_mode") || message.contains("family_mode_status") {
            return String(localized: "Checking in for yourself isn't available right now. Please try again later.", comment: "For myself: the server doesn't have it yet")
        }
        return message
    }
}

/// A time picker's value as the server's "HH:mm", and back. POSIX, so the region's
/// digits and 12-hour setting can't change it.
enum CheckinTimeFormat {
    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }

    static func string(from date: Date) -> String {
        formatter().string(from: date)
    }

    /// Accepts Postgres TIME ("08:30:00") too.
    static func date(from time: String) -> Date? {
        formatter().date(from: String(time.prefix(5)))
    }
}
