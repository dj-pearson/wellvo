import Foundation

/// What a receiver can ask for from the "I need help" button.
enum UrgentRequestKind: Equatable {
    case needHelp
    case callMe

    var responseType: CheckInResponseType {
        switch self {
        case .needHelp: return .needHelp
        case .callMe: return .callMe
        }
    }
}

/// Why an urgent request is not shown as sent.
enum UrgentRequestFailure: Equatable {
    /// No connection, so the request never left this phone. Nothing is queued:
    /// a request for help that arrives hours later is not help.
    case offline
    /// The server took the request but had no way to reach anyone.
    case nobodyReached
    /// The request may have arrived, but nothing said that anyone was told: it
    /// timed out, or the server is too old to report it.
    case unconfirmed
    /// The server refused or failed the request.
    case failed

    init(error: Error, isOnline: Bool) {
        guard isOnline else {
            self = .offline
            return
        }
        guard OfflineCheckInService.isConnectivityError(error) else {
            self = .failed
            return
        }
        let nsError = error as NSError
        let mayHaveArrived: Bool
        if let networkError = error as? NetworkError, case .deadlineExceeded = networkError {
            mayHaveArrived = true
        } else {
            mayHaveArrived = nsError.domain == NSURLErrorDomain
                && (nsError.code == NSURLErrorTimedOut || nsError.code == NSURLErrorNetworkConnectionLost)
        }
        self = mayHaveArrived ? .unconfirmed : .offline
    }

    var message: String {
        switch self {
        case .offline:
            return String(localized: "You're offline. Your request has not reached anyone yet, and it won't send by itself. Call someone, or try again when you have a signal.", comment: "Urgent request result: offline")
        case .nobodyReached:
            return String(localized: "We couldn't reach anyone in your family. Please call someone now.", comment: "Urgent request result: the server had nobody to notify")
        case .unconfirmed:
            return String(localized: "We can't tell if your family got your request. Please call someone, or try again.", comment: "Urgent request result: no confirmation")
        case .failed:
            return String(localized: "Your request didn't go through. Please call someone, or try again.", comment: "Urgent request result: server error")
        }
    }
}

/// Where the current urgent request stands. Only `.sent` may be shown as success.
enum UrgentRequestState: Equatable {
    case idle
    case sending(UrgentRequestKind)
    case sent(UrgentRequestKind)
    case notSent(UrgentRequestKind, UrgentRequestFailure)

    /// Headline for the result, on the sheet and beside the home screen button.
    var title: String? {
        switch self {
        case .idle:
            return nil
        case .sending:
            return String(localized: "Telling your family...", comment: "Urgent request in progress")
        case .sent:
            return String(localized: "Sent to your family", comment: "Urgent request result: someone was alerted")
        case .notSent(_, .unconfirmed):
            return String(localized: "Not confirmed", comment: "Urgent request result: may not have arrived")
        case .notSent:
            return String(localized: "Not sent", comment: "Urgent request result: nobody was alerted")
        }
    }

    var detail: String? {
        switch self {
        case .idle, .sending:
            return nil
        case .sent(.needHelp):
            return String(localized: "They know you need help. If nobody gets in touch soon, call them.", comment: "Urgent request sent: need help")
        case .sent(.callMe):
            return String(localized: "They know you want a call. If nobody calls soon, call them.", comment: "Urgent request sent: call me")
        case .notSent(_, let failure):
            return failure.message
        }
    }

    /// Spoken by VoiceOver when the state changes.
    var announcement: String? {
        guard let title else { return nil }
        guard let detail else { return title }
        return "\(title). \(detail)"
    }
}

/// The server's answer to an urgent request.
struct UrgentSendResult: Decodable {
    /// Whether anyone in the family was told. nil when the server predates the field.
    let alerted: Bool?
    let checkIn: CheckIn?

    enum CodingKeys: String, CodingKey {
        case alerted
        case checkIn = "checkin"
    }

    init(alerted: Bool?, checkIn: CheckIn?) {
        self.alerted = alerted
        self.checkIn = checkIn
    }

    /// Lenient: an unreadable check-in row must not turn a delivered alert into
    /// a failure.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        alerted = try? container.decodeIfPresent(Bool.self, forKey: .alerted)
        checkIn = try? container.decodeIfPresent(CheckIn.self, forKey: .checkIn)
    }
}

/// The person the receiver can phone when a request does not get through.
struct UrgentContact: Codable, Equatable {
    let name: String
    let phone: String

    /// nil when the stored number has nothing to dial.
    var callURL: URL? { Self.callURL(for: phone) }

    static func callURL(for phone: String) -> URL? {
        let allowed = Set("+0123456789")
        let digits = String(phone.filter { allowed.contains($0) })
        return digits.isEmpty ? nil : URL(string: "tel:\(digits)")
    }

    /// The owner if they have a phone number, otherwise the first viewer who does.
    static func choose(from members: [FamilyMember], excluding receiverId: UUID) -> UrgentContact? {
        let candidates = members.filter { $0.userId != receiverId && $0.status == .active }
        let ordered = candidates.filter { $0.role == .owner } + candidates.filter { $0.role == .viewer }
        for member in ordered {
            guard let user = member.user, let phone = user.phone, callURL(for: phone) != nil else { continue }
            return UrgentContact(name: user.displayName, phone: phone)
        }
        return nil
    }
}

/// Remembers the contact so "Call" works with no data connection. In the
/// Keychain because it is someone else's phone number; keyed per user and
/// removed on sign-out.
enum UrgentContactStore {
    private static let keyPrefix = "dailyok.urgentContact."

    static func save(_ contact: UrgentContact, for userId: UUID) {
        guard let data = try? JSONEncoder().encode(contact),
              let value = String(data: data, encoding: .utf8) else { return }
        _ = KeychainService.save(key: keyPrefix + userId.uuidString, value: value)
    }

    static func load(for userId: UUID) -> UrgentContact? {
        guard let value = KeychainService.load(key: keyPrefix + userId.uuidString) else { return nil }
        return try? JSONDecoder().decode(UrgentContact.self, from: Data(value.utf8))
    }

    static func remove(for userId: UUID) {
        KeychainService.delete(key: keyPrefix + userId.uuidString)
    }
}
