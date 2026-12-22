import Foundation

/// Whose account is deleted. Everyone types the same word; what it means for the
/// family differs, and that is what the confirmation has to say.
enum AccountDeletion: CaseIterable {
    case owner
    case receiver
    case viewer
    /// Signed in, but in no family (yet, or any more).
    case noFamily

    static let confirmationWord = "DELETE"

    /// Typing it is the point, not the shift key or a space the keyboard added.
    static func isConfirmed(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == confirmationWord
    }

    /// The whole confirmation. Deleting the account can't cancel an App Store
    /// subscription, so whoever has one is told, whatever their role is now.
    func warning(hasSubscription: Bool) -> String {
        var parts = [consequences]
        if hasSubscription {
            parts.append(String(localized: "It does NOT cancel your App Store subscription: tap Manage Subscription to cancel it first, or you may keep being billed.", comment: "Delete account confirmation, active subscription"))
        }
        parts.append(String(localized: "Type DELETE to confirm. This action cannot be undone.", comment: "Delete account confirmation, last sentence. Do not translate DELETE"))
        return parts.joined(separator: " ")
    }

    private var consequences: String {
        switch self {
        case .owner:
            return String(localized: "This will permanently delete your account, your family group, all check-in history, and remove all members. Nobody will be alerted about a missed check-in any more.", comment: "Delete account confirmation, family owner")
        case .receiver:
            return String(localized: "This will permanently delete your account and your check-in history. You won't be asked to check in any more, and your family won't be alerted if something is wrong. We'll tell the person who set up your family that you have left Daily OK.", comment: "Delete account confirmation, someone who checks in")
        case .viewer:
            return String(localized: "This will permanently delete your account. You won't get your family's alerts any more. We'll tell the person who set up the family that you have left Daily OK. Check-ins go on for everyone else.", comment: "Delete account confirmation, someone who gets alerts")
        case .noFamily:
            return String(localized: "This will permanently delete your account and everything saved with it.", comment: "Delete account confirmation, someone in no family")
        }
    }
}

/// What `AuthViewModel.deleteAccount` does besides signing out, so it can be tested.
struct AccountDeletionDependencies {
    var deleteOnServer: @MainActor () async throws -> Void
    /// Reminders this phone would still show for someone who no longer checks in.
    var clearReminders: @MainActor () async -> Void

    @MainActor
    static var live: AccountDeletionDependencies {
        AccountDeletionDependencies(
            deleteOnServer: { try await AuthService.shared.deleteAccount() },
            clearReminders: {
                await PushNotificationService.shared.cancelLocalCheckinFallback()
                await ReceiverCheckInAftermath.removeDeliveredCheckInRequests()
            }
        )
    }
}
