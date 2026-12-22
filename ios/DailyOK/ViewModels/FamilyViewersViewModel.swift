import SwiftUI

/// The server calls behind the viewers screen, as a seam for tests.
struct FamilyViewersDependencies {
    var list: @MainActor (_ familyId: UUID) async throws -> FamilyViewerList
    var invite: @MainActor (_ familyId: UUID, _ name: String, _ phone: String) async throws -> InviteDetails
    var revokeInvite: @MainActor (_ familyId: UUID, _ inviteId: UUID) async throws -> Void
    var remove: @MainActor (_ familyId: UUID, _ userId: UUID) async throws -> Void

    @MainActor
    static var live: FamilyViewersDependencies {
        FamilyViewersDependencies(
            list: { familyId in try await FamilyService.shared.viewers(familyId: familyId) },
            invite: { familyId, name, phone in
                try await FamilyService.shared.inviteViewer(familyId: familyId, name: name, phone: phone)
            },
            revokeInvite: { familyId, inviteId in
                try await FamilyService.shared.revokeViewerInvite(familyId: familyId, inviteId: inviteId)
            },
            remove: { familyId, userId in
                try await FamilyService.shared.removeViewer(familyId: familyId, userId: userId)
            }
        )
    }
}

/// Lists, invites and removes the people who are told about a missed check-in.
@MainActor
final class FamilyViewersViewModel: ObservableObject {
    /// nil until the server has answered once. Never read it as "nobody".
    @Published private(set) var list: FamilyViewerList?
    @Published private(set) var isLoading = false
    @Published private(set) var isWorking = false
    @Published var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @Published var name = ""
    @Published var phone = ""
    /// Drives the Messages composer. The invite exists already; this sends it.
    @Published var pendingInvite: InviteDetails?

    let familyId: UUID
    private let dependencies: FamilyViewersDependencies

    init(familyId: UUID, dependencies: FamilyViewersDependencies? = nil) {
        self.familyId = familyId
        self.dependencies = dependencies ?? .live
    }

    var canInvite: Bool {
        !isWorking && list?.full == false
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && phone.filter(\.isNumber).count >= 10
    }

    func load() async {
        errorMessage = nil
        await refresh()
    }

    /// Leaves an earlier message in place, so a failed action stays explained
    /// after the list is read again.
    private func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            list = try await dependencies.list(familyId)
        } catch {
            // An old list would show people who may be gone.
            list = nil
            if errorMessage == nil { errorMessage = SoloText.failure(error) }
        }
    }

    func sendInvite() async {
        guard canInvite else { return }
        let invitedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let invitedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        await run {
            let details = try await self.dependencies.invite(self.familyId, invitedName, invitedPhone)
            self.name = ""
            self.phone = ""
            self.pendingInvite = details
        }
    }

    /// Sends the same link and code again; the server need not make new ones.
    func resend(_ invite: ViewerInvite) {
        guard let message = invite.inviteMessage, let phone = invite.phone else { return }
        errorMessage = nil
        pendingInvite = InviteDetails(
            phone: phone,
            message: message,
            pairingCode: invite.pairingCode,
            inviteLink: invite.inviteLink
        )
    }

    func composerFinished(sent: Bool) {
        errorMessage = sent
            ? nil
            : String(localized: "The invite wasn't sent. Use Send Again below when you're ready.", comment: "Viewers screen: the Messages composer was cancelled")
    }

    func revoke(_ invite: ViewerInvite) async {
        await run { try await self.dependencies.revokeInvite(self.familyId, invite.id) }
    }

    func remove(_ viewer: FamilyViewer) async {
        await run { try await self.dependencies.remove(self.familyId, viewer.userId) }
    }

    /// Runs one change, then reads the list again whichever way it went: a refusal
    /// (plan full, already used) usually means that the list on screen is old.
    private func run(_ action: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        errorMessage = nil
        do {
            try await action()
        } catch {
            errorMessage = SoloText.failure(error)
        }
        await refresh()
    }
}
