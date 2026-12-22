import SwiftUI

enum SoloSetupStep: Int, CaseIterable {
    case schedule
    case friend
    case notifications
}

/// The server calls 'For myself' setup makes, as a seam for tests.
struct SoloSetupDependencies {
    var saveName: @MainActor (_ name: String) async throws -> Void
    var findOwnedFamily: @MainActor () async throws -> Family?
    var insertFamily: @MainActor (_ name: String) async throws -> Family
    /// Turns the family solo and sets the owner's own schedule, in one transaction.
    var startSolo: @MainActor (_ familyId: UUID, _ checkinTime: String, _ timezone: String) async throws -> FamilyModeStatus
    var requestNotifications: @MainActor () async -> Bool

    @MainActor
    static var live: SoloSetupDependencies {
        SoloSetupDependencies(
            saveName: { name in try await AuthService.shared.updateDisplayName(name) },
            findOwnedFamily: { try await FamilyService.shared.ownedFamily() },
            insertFamily: { name in try await FamilyService.shared.insertFamily(name: name) },
            startSolo: { familyId, checkinTime, timezone in
                try await FamilyService.shared.setFamilyMode(
                    .solo, familyId: familyId, checkinTime: checkinTime, timezone: timezone
                )
            },
            requestNotifications: { (try? await PushNotificationService.shared.requestPermission()) ?? false }
        )
    }
}

/// Setup for someone who checks in for themselves.
@MainActor
final class SoloSetupViewModel: ObservableObject {
    @Published private(set) var step: SoloSetupStep = .schedule
    /// The user's own name. Friends see it in the invite and the alert.
    @Published var name: String
    @Published var checkinTime: Date
    @Published private(set) var isLoading = false
    @Published var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @Published private(set) var notificationDenied = false
    /// Set once the server has made the family solo with this user's schedule.
    @Published private(set) var familyId: UUID?
    /// The name saved here, for the profile already in memory.
    @Published private(set) var savedName: String?

    /// Sign in with Apple can leave the placeholder "User" as the name.
    let asksForName: Bool
    private var family: Family?
    private let dependencies: SoloSetupDependencies

    init(currentName: String?, dependencies: SoloSetupDependencies? = nil) {
        let known = (currentName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isPlaceholder = known.isEmpty || known == "User"
        asksForName = isPlaceholder
        name = isPlaceholder ? "" : known
        checkinTime = CheckinTimeFormat.date(from: "09:00") ?? Date()
        self.dependencies = dependencies ?? .live
    }

    func start() async {
        guard !isLoading else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asksForName || (!trimmed.isEmpty && trimmed.count <= 80) else {
            errorMessage = String(localized: "Please enter your name, so your friends know who the alert is about.", comment: "For myself setup: name missing or too long")
            return
        }
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil
        do {
            if asksForName, savedName != trimmed {
                try await dependencies.saveName(trimmed)
                savedName = trimmed
            }
            // Never a second family: every screen uses the earliest one.
            let target: Family
            if let family {
                target = family
            } else if let owned = try await dependencies.findOwnedFamily() {
                target = owned
            } else {
                target = try await dependencies.insertFamily(
                    String(localized: "\(String(trimmed.prefix(80)))'s check-ins", comment: "Name of a For myself family; the argument is the user's name")
                )
            }
            // Before anything else can fail, so a retry reuses it.
            family = target

            let status = try await dependencies.startSolo(
                target.id, CheckinTimeFormat.string(from: checkinTime), TimeZone.current.identifier
            )
            guard status.mode == .solo else {
                errorMessage = String(localized: "Your check-ins weren't set up. Please try again.", comment: "For myself setup: the server didn't switch the family")
                return
            }
            familyId = target.id
            step = .friend
        } catch {
            errorMessage = SoloText.failure(error)
        }
    }

    func continueFromFriends() {
        step = .notifications
    }

    func goBack() {
        guard let previous = SoloSetupStep(rawValue: step.rawValue - 1) else { return }
        errorMessage = nil
        step = previous
    }

    /// True when setup is done. A refusal stays on the step, to say what it costs.
    func requestNotifications() async -> Bool {
        let granted = await dependencies.requestNotifications()
        notificationDenied = !granted
        return granted
    }
}
