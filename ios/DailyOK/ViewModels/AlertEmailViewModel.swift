import SwiftUI

/// The server calls behind the alert email switch, as a seam for tests.
struct AlertEmailDependencies {
    /// nil when the server has no such setting, or can't send email.
    var load: @MainActor () async throws -> AlertEmailSettings?
    var save: @MainActor (_ isOn: Bool) async throws -> Void

    static var live: AlertEmailDependencies {
        AlertEmailDependencies(
            load: { try await AlertEmailService.load() },
            save: { isOn in try await AlertEmailService.save(isOn) }
        )
    }
}

@MainActor
final class AlertEmailViewModel: ObservableObject {
    enum Phase: Equatable {
        /// Not known yet. Nothing is shown, so a switch can't appear and vanish.
        case checking
        /// The server has no such setting, or can't send email: no switch.
        case unavailable
        /// The setting couldn't be read. Never shown as "off".
        case failed
        case ready
    }

    @Published private(set) var phase: Phase = .checking
    @Published private(set) var isOn = false
    @Published private(set) var address: String?
    @Published private(set) var isSaving = false
    @Published private(set) var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }

    private let dependencies: AlertEmailDependencies
    private var saveCount = 0

    init(dependencies: AlertEmailDependencies? = nil) {
        self.dependencies = dependencies ?? .live
    }

    /// Someone without an address can still turn it off.
    var canChange: Bool {
        phase == .ready && !isSaving && (isOn || address != nil)
    }

    var explanation: String {
        guard let address else {
            return String(localized: "Your account has no confirmed email address, so we can't send you alert emails.", comment: "Settings: the alert email switch can't be used")
        }
        return String(localized: "With this on, alerts about missed check-ins and requests for help also go to \(address). Email can arrive late, so keep notifications on too.", comment: "Settings: below the alert email switch; the value is an email address")
    }

    func load() async {
        // It could read the choice from before the save, and put the switch back.
        guard !isSaving else { return }
        let savesBefore = saveCount
        do {
            let settings = try await dependencies.load()
            // Read before a change made in the meantime.
            guard savesBefore == saveCount else { return }
            guard let settings else {
                phase = .unavailable
                return
            }
            // The server has the change that seemed to fail after all.
            if settings.isOn != isOn { errorMessage = nil }
            isOn = settings.isOn
            address = settings.address
            phase = .ready
        } catch {
            // A switch already on screen stays: it was read before.
            if phase != .ready { phase = .failed }
        }
    }

    /// The switch moves at once and goes back if the server doesn't take it.
    /// The task is for tests to wait on.
    @discardableResult
    func setOn(_ newValue: Bool) -> Task<Void, Never>? {
        guard canChange, newValue != isOn else { return nil }
        saveCount += 1
        isOn = newValue
        isSaving = true
        errorMessage = nil
        return Task {
            do {
                try await dependencies.save(newValue)
            } catch {
                isOn = !newValue
                errorMessage = newValue
                    ? String(localized: "That wasn't saved, so alert emails are still off. Check your connection and try again.", comment: "Settings: turning alert emails on failed")
                    : String(localized: "That wasn't saved, so alert emails are still on. Check your connection and try again.", comment: "Settings: turning alert emails off failed")
            }
            isSaving = false
        }
    }
}
