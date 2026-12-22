import SwiftUI

/// What the 'For myself' home knows about the user's own check-ins.
struct SoloHomeSnapshot {
    let family: Family
    let status: FamilyModeStatus
    /// nil when it couldn't be read; the screen then claims nothing about it.
    var viewers: FamilyViewerList?
    var settings: ReceiverSettings?
}

struct SoloHomeDependencies {
    var load: @MainActor () async throws -> SoloHomeSnapshot
    var saveSettings: @MainActor (_ settings: ReceiverSettings, _ updates: [String: String]) async throws -> ReceiverSettings
    var leave: @MainActor (_ familyId: UUID) async throws -> FamilyModeStatus
    var cancelReminder: @MainActor () async -> Void

    @MainActor
    static var live: SoloHomeDependencies {
        SoloHomeDependencies(
            load: {
                guard let family = try await FamilyService.shared.ownedFamily() else {
                    throw FamilyError.familyNotFound
                }
                return SoloHomeSnapshot(
                    family: family,
                    status: try await FamilyService.shared.familyModeStatus(familyId: family.id),
                    viewers: try? await FamilyService.shared.viewers(familyId: family.id),
                    settings: try? await FamilyService.shared.ownReceiverSettings(familyId: family.id)
                )
            },
            saveSettings: { settings, updates in
                try await FamilyService.shared.updateReceiverSettings(id: settings.id, updates: updates)
            },
            leave: { familyId in
                try await FamilyService.shared.setFamilyMode(.family, familyId: familyId)
            },
            cancelReminder: { await PushNotificationService.shared.cancelLocalCheckinFallback() }
        )
    }
}

enum SoloSheet: String, Identifiable {
    case friends
    case schedule
    case settings
    var id: String { rawValue }

    /// Where each reason is fixed, once each. The plan is in the account settings.
    static func fixes(for reasons: [SoloAlertState.Reason]) -> [SoloSheet] {
        var result: [SoloSheet] = []
        for reason in reasons {
            let sheet: SoloSheet
            switch reason {
            case .noFriends: sheet = .friends
            case .alertsOff, .paused: sheet = .schedule
            case .notRunning: sheet = .settings
            }
            if !result.contains(sheet) { result.append(sheet) }
        }
        return result
    }
}

@MainActor
final class SoloHomeViewModel: ObservableObject {
    @Published private(set) var snapshot: SoloHomeSnapshot?
    /// The latest load failed: what is in `snapshot` may no longer be true.
    @Published private(set) var loadFailed = false
    @Published private(set) var isWorking = false
    @Published var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @Published var sheet: SoloSheet?
    /// This family is no longer solo, stopped here or on another phone.
    @Published private(set) var hasLeft = false

    private let dependencies: SoloHomeDependencies

    init(dependencies: SoloHomeDependencies? = nil) {
        self.dependencies = dependencies ?? .live
    }

    /// nil before the first answer, so nothing flashes on opening the app.
    var alertState: SoloAlertState? {
        if loadFailed { return .unknown }
        guard let snapshot else { return nil }
        return SoloAlertState.resolve(
            status: snapshot.status,
            settings: snapshot.settings,
            openInvites: snapshot.viewers?.invites.count ?? 0
        )
    }

    var leaveWarning: String {
        SoloText.leaveWarning(
            friendCount: loadFailed ? nil : snapshot?.status.viewerCount,
            paidViewers: snapshot?.family.maxViewers ?? 0
        )
    }

    func load() async {
        do {
            let loaded = try await dependencies.load()
            snapshot = loaded
            loadFailed = false
            if loaded.status.mode != .solo {
                // Stopped on another phone: this one's own reminder is still set.
                await dependencies.cancelReminder()
                hasLeft = true
            }
        } catch {
            loadFailed = true
        }
    }

    /// Only what changed, so a setting changed elsewhere isn't overwritten.
    nonisolated static func updates(
        from settings: ReceiverSettings, time: String, paused: Bool, alertsOn: Bool
    ) -> [String: String] {
        var updates: [String: String] = [:]
        if time != String(settings.checkinTime.prefix(5)) {
            updates["checkin_time"] = time
            // The other schedule types don't use this time on every day.
            updates["schedule_type"] = ScheduleType.daily.rawValue
        }
        if paused != settings.schedulePaused { updates["schedule_paused"] = String(paused) }
        if alertsOn != settings.escalationEnabled { updates["escalation_enabled"] = String(alertsOn) }
        return updates
    }

    func save(time: String, paused: Bool, alertsOn: Bool) async -> Bool {
        guard !isWorking, let settings = snapshot?.settings else { return false }
        let updates = Self.updates(from: settings, time: time, paused: paused, alertsOn: alertsOn)
        guard !updates.isEmpty else { return true }
        isWorking = true
        defer { isWorking = false }
        errorMessage = nil
        do {
            let saved = try await dependencies.saveSettings(settings, updates)
            snapshot?.settings = saved
            return true
        } catch {
            errorMessage = SoloText.failure(error)
            return false
        }
    }

    func leave() async {
        guard !isWorking, let familyId = snapshot?.family.id else { return }
        isWorking = true
        defer { isWorking = false }
        errorMessage = nil
        do {
            let status = try await dependencies.leave(familyId)
            guard status.mode != .solo else {
                errorMessage = String(localized: "Your check-ins are still on. Please try again.", comment: "Leaving For myself didn't work")
                return
            }
            // This phone's own "you haven't checked in" reminder.
            await dependencies.cancelReminder()
            hasLeft = true
        } catch {
            errorMessage = SoloText.failure(error)
        }
    }
}
