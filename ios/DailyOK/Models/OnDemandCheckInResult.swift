import Foundation

/// The server's answer to "check on them now". The request exists either way;
/// this says whether anything reached them. Mirrors PromptDelivery.kt.
struct OnDemandCheckInResult: Decodable {
    enum Delivery: Equatable {
        /// A device got it, or the server is too old to say.
        case sent
        case phoneNotReached
        /// They check in by text, so there is no app or device to reach.
        case textNotSent
    }

    let delivery: Delivery

    private enum CodingKeys: String, CodingKey {
        case deviceReached = "device_reached"
        case channel
    }

    init(deviceReached: Bool?, channel: String?) {
        if deviceReached != false {
            delivery = .sent
        } else {
            delivery = channel == "sms" ? .textNotSent : .phoneNotReached
        }
    }

    /// Lenient: the request was made, so an odd field is not a failure.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let deviceReached = try? container.decodeIfPresent(Bool.self, forKey: .deviceReached)
        let channel = try? container.decodeIfPresent(String.self, forKey: .channel)
        self.init(deviceReached: deviceReached, channel: channel)
    }
}

/// A request that got to nobody, and who to call instead.
struct UnreachedPrompt: Equatable {
    let name: String
    let phone: String?
    let byText: Bool

    /// nil when the request was sent, so there is nothing to say.
    init?(name: String, phone: String?, delivery: OnDemandCheckInResult.Delivery) {
        guard delivery != .sent else { return nil }
        self.name = name
        self.phone = phone
        byText = delivery == .textNotSent
    }

    /// nil when there is no number to call.
    var callURL: URL? { phone.flatMap(UrgentContact.callURL(for:)) }

    var title: String {
        byText
            ? String(localized: "Couldn't text \(name)", comment: "Title when a check-in request by text message was not sent")
            : String(localized: "Couldn't reach \(name)'s phone", comment: "Title when a check-in request reached no device")
    }

    var message: String {
        let detail = byText
            ? String(localized: "Your check-in request didn't go through to \(name). Give them a call instead.", comment: "Shown when a check-in request by text message was not sent")
            : String(localized: "\(name) may not have seen your check-in request. Give them a call instead.", comment: "Shown when a check-in request reached no device")
        guard callURL == nil else { return detail }
        return detail + " " + String(localized: "There's no phone number saved for \(name), so use the one in your contacts.", comment: "Shown when a check-in request reached nobody and there is no number to call")
    }
}
