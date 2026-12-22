import Foundation

/// Whether someone still owes an "I'm OK", for any screen with the check-in
/// button. The same rule as `CheckInService.latestOpenRequest` and
/// `ReceiverViewModel` on Android: change them together.
struct CheckInPrompt {
    /// The newest request an "I'm OK" would still answer: a later window, or the
    /// family checking again. nil when there is none.
    let openRequest: CheckInRequest?
    /// There is an answer today and nothing newer to answer: hide the button.
    let isAnswered: Bool

    /// - Parameters:
    ///   - requests: the receiver's requests, in any order and with any status.
    ///   - answeredAt: their last answer today, sent or still queued on this phone.
    init(requests: [CheckInRequest], answeredAt: Date?) {
        // A missed day-level request doesn't count: the server answers a second
        // check-in of the day with the first, so the button would never go away.
        let newest = requests
            .filter { $0.status == .pending || ($0.status == .missed && $0.slotKey != nil) }
            .max { $0.createdAt < $1.createdAt }

        if let answeredAt, let newest, newest.createdAt <= answeredAt {
            openRequest = nil
        } else {
            openRequest = newest
        }
        isAnswered = answeredAt != nil && openRequest == nil
    }
}
