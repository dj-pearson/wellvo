import Foundation

/// Someone whose missed check-ins alert this user, who is a viewer in their family.
struct WatchedPerson: Identifiable, Equatable {
    let userId: UUID
    let familyId: UUID
    let name: String
    let familyName: String
    let phone: String?

    var id: String { familyId.uuidString + userId.uuidString }
}

enum WatchOver {
    /// Everyone who checks in to `families`, where `me` is a viewer: the receivers, or
    /// the owner in a family of someone who checks in for themselves.
    static func people(me: UUID, families: [Family], members: [FamilyMember]) -> [WatchedPerson] {
        var people: [WatchedPerson] = []
        for family in families {
            let active = members.filter { $0.familyId == family.id && $0.status == .active && $0.userId != me }
            let watched = family.mode == .solo
                ? active.filter { $0.userId == family.ownerId }
                : active.filter { $0.role == .receiver }
            for member in watched {
                let name = member.user?.displayName ?? ""
                people.append(WatchedPerson(
                    userId: member.userId,
                    familyId: family.id,
                    name: name.isEmpty ? family.name : name,
                    familyName: family.name,
                    phone: member.user?.phone
                ))
            }
        }
        return people.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The membership whose family the app shows: the one they check in to, then one they
    /// only get alerts about, as in `FamilyService.getCurrentHome()`. Expects the
    /// earliest join first.
    static func homeMembership(_ memberships: [FamilyMember]) -> FamilyMember? {
        memberships.first { $0.role == .owner }
            ?? memberships.first { $0.role == .receiver }
            ?? memberships.first
    }

    /// "Today at 9:15 AM", in the phone's own zone and language.
    static func describe(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}

/// A tapped alert about someone's check-in, location or battery, or their call for help.
struct AlertTap: Equatable {
    let receiverId: UUID
    /// Sent to viewers only, so it can't be about someone in this user's own family.
    let isForViewers: Bool

    init(receiverId: UUID, isForViewers: Bool) {
        self.receiverId = receiverId
        self.isForViewers = isForViewers
    }

    private static let types: Set<String> = [
        "viewer_alert", "owner_alert", "need_help", "call_me", "geofence_alert", "low_battery_alert",
    ]

    /// nil for anything else, such as a prompt for the user's own check-in.
    init?(userInfo: [AnyHashable: Any]) {
        guard let type = userInfo["type"] as? String, Self.types.contains(type),
              let id = (userInfo["receiver_id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        self.init(receiverId: id, isForViewers: type == "viewer_alert" || userInfo["recipient_role"] as? String == "viewer")
    }

    /// Whether to open the list when it couldn't be loaded, so that a retry is at hand.
    /// Otherwise the home screen stays, which may well be about this person.
    func opensWhenUnknown(role: UserRole) -> Bool {
        isForViewers || role == .viewer
    }
}

// MARK: - An invite for someone who already uses the app

enum InviteSource: Equatable {
    case link(String)
    case code(String)
}

/// What an invite is for, from POST /preview-invite.
struct InvitePreview: Decodable, Equatable {
    struct Refusal: Decodable, Equatable {
        /// Written for the person reading it.
        let error: String
        let reason: String
    }

    let role: String
    let ownerName: String?
    let checkinTime: String?
    let refusal: Refusal?

    enum CodingKeys: String, CodingKey {
        case role, refusal
        case ownerName = "owner_name"
        case checkinTime = "checkin_time"
    }

    var isViewer: Bool { role == UserRole.viewer.rawValue }
}

enum InviteStep: Equatable {
    case closed
    case enterCode
    /// `quietly` when a link was opened: most often it is one they accepted long ago,
    /// and then there is nothing to show.
    case checking(quietly: Bool)
    case ask(InvitePreview)
    case stopped(message: String, canRetry: Bool)
    case joined(InvitePreview)

    /// People tap the link in the old text message just to open the app, so a link to
    /// the family they are in says nothing.
    static func after(_ preview: InvitePreview, from source: InviteSource) -> InviteStep {
        if let refusal = preview.refusal {
            if refusal.reason == "already_member", case .link = source { return .closed }
            return .stopped(message: refusal.error, canRetry: false)
        }
        guard preview.isViewer || preview.role == UserRole.receiver.rawValue else {
            return .stopped(
                message: String(localized: "Update Daily OK to use this invite.", comment: "An invite of a kind this version doesn't know"),
                canRetry: false
            )
        }
        return .ask(preview)
    }

    /// The link to ask about over the home screen. It waits until there is a home, and
    /// for the server's word on it. With no family, `AppHome` opens the join screens.
    static func linkToAsk(role: UserRole?, resolution: AppState.RoleResolution, token: String?) -> String? {
        role != nil && resolution != .resolving ? token : nil
    }
}

enum InviteText {
    static func title(_ invite: InvitePreview) -> String {
        let owner = invite.ownerName ?? ""
        let name = owner.isEmpty ? String(localized: "Someone", comment: "Who sent an invite, when the name is not known") : owner
        return invite.isViewer
            ? String(localized: "\(name) invited you to get alerts", comment: "Asks whether to accept a viewer invite")
            : String(localized: "\(name) invited you to check in", comment: "Asks whether to accept an invite to check in")
    }

    static func body(_ invite: InvitePreview) -> String {
        if invite.isViewer {
            return String(localized: "If a daily check-in is missed, we'll alert you. You won't be asked to check in for this family, and everything you use now stays as it is.", comment: "What accepting a viewer invite means")
        }
        guard let time = invite.checkinTime.map(formatCheckinTimeForDisplay) else {
            return String(localized: "We'll ask you to tap \"I'm OK\" every day, and tell them if you don't. The check-in button becomes your main screen.", comment: "What accepting an invite to check in means")
        }
        return String(localized: "We'll ask you to tap \"I'm OK\" every day at \(time), and tell them if you don't. The check-in button becomes your main screen.", comment: "What accepting an invite to check in means")
    }

    static func joined(_ invite: InvitePreview) -> String {
        invite.isViewer
            ? String(localized: "We'll alert you if a daily check-in is missed. To see how they are, open \"Who you watch over\".", comment: "A viewer invite was accepted")
            : String(localized: "We'll ask you to check in every day.", comment: "An invite to check in was accepted")
    }

    static func failure(_ error: Error) -> String {
        if OfflineCheckInService.isConnectivityError(error) {
            return String(localized: "We couldn't reach Daily OK. Check your connection and try again.", comment: "Opening an invite failed offline")
        }
        let fallback = String(localized: "We couldn't open this invite right now. Please try again later.", comment: "Opening an invite failed")
        // 404: a server that can't show what an invite is for yet.
        if (error as? EdgeFunctionsClient.HTTPError)?.status == 404 { return fallback }
        return edgeErrorMessage(error, fallback: fallback)
    }

    /// Whether the server gave its final word, so that asking again changes nothing.
    static func isFinal(_ error: Error) -> Bool {
        guard let status = (error as? EdgeFunctionsClient.HTTPError)?.status else { return false }
        return (400..<500).contains(status) && ![401, 404, 408, 429].contains(status)
    }
}
