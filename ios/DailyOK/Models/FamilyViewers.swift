import Foundation

/// The answer of POST /family-viewers, action "list": who is told when a check-in
/// is missed. Dates are left out, so an unexpected format can't hide the list.
struct FamilyViewerList: Decodable, Equatable {
    /// What the plan allows, the free friend of a solo family included.
    let maxViewers: Int
    /// People and open invites fill the plan: offer no "add".
    let full: Bool
    let viewers: [FamilyViewer]
    let invites: [ViewerInvite]

    enum CodingKeys: String, CodingKey {
        case full, viewers, invites
        case maxViewers = "max_viewers"
    }
}

struct FamilyViewer: Decodable, Equatable, Identifiable {
    let userId: UUID
    let name: String?
    var id: UUID { userId }

    enum CodingKeys: String, CodingKey {
        case name
        case userId = "user_id"
    }
}

struct ViewerInvite: Decodable, Equatable, Identifiable {
    let id: UUID
    let name: String?
    let phone: String?
    let inviteLink: String?
    let pairingCode: String?
    let inviteMessage: String?

    enum CodingKeys: String, CodingKey {
        case id, name, phone
        case inviteLink = "invite_link"
        case pairingCode = "pairing_code"
        case inviteMessage = "invite_message"
    }
}

/// The answer of action "invite". Nothing has been sent: the phone sends the message.
struct ViewerInviteResponse: Decodable {
    let inviteMessage: String
    let inviteLink: String?
    let pairingCode: String?

    enum CodingKeys: String, CodingKey {
        case inviteMessage = "invite_message"
        case inviteLink = "invite_link"
        case pairingCode = "pairing_code"
    }
}
