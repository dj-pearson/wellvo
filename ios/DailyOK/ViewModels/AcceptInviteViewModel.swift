import SwiftUI

/// The server calls behind accepting an invite, as a seam for tests.
struct AcceptInviteDependencies {
    var preview: @MainActor (_ source: InviteSource) async throws -> InvitePreview
    var accept: @MainActor (_ source: InviteSource) async throws -> Void
    /// An alert is a notification. Someone who never checked in may not have been asked.
    var askForNotifications: @MainActor () async -> Void

    @MainActor
    static var live: AcceptInviteDependencies {
        AcceptInviteDependencies(
            preview: { source in try await FamilyService.shared.previewInvite(source) },
            accept: { source in
                switch source {
                case .link(let token): _ = try await FamilyService.shared.acceptInvite(token: token)
                case .code(let code): _ = try await FamilyService.shared.redeemPairingCode(code)
                }
            },
            askForNotifications: { _ = try? await PushNotificationService.shared.requestPermission() }
        )
    }
}

/// An invite for someone who already uses the app: say what it is for, and join only
/// when they accept. People with no family yet have `ReceiverOnboardingView` instead.
@MainActor
final class AcceptInviteViewModel: ObservableObject {
    @Published private(set) var step: InviteStep = .closed
    @Published private(set) var isWorking = false
    @Published private(set) var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @Published var code = ""

    private var source: InviteSource?
    private let dependencies: AcceptInviteDependencies

    init(dependencies: AcceptInviteDependencies? = nil) {
        self.dependencies = dependencies ?? .live
    }

    var isShowing: Bool {
        step != .closed && step != .checking(quietly: true)
    }

    var hasJoined: Bool {
        if case .joined = step { return true }
        return false
    }

    func openLink(_ token: String) async {
        close()
        source = .link(token)
        await preview(quietly: true)
    }

    func enterCode() {
        close()
        step = .enterCode
    }

    func submitCode() async {
        guard step == .enterCode, code.count == 6, !isWorking else { return }
        source = .code(code)
        await preview()
    }

    func retry() async {
        await preview()
    }

    private func preview(quietly: Bool = false) async {
        guard let source else { return }
        let isCode = step == .enterCode
        if !isCode { step = .checking(quietly: quietly) }
        errorMessage = nil
        isWorking = true
        let next: InviteStep
        do {
            next = InviteStep.after(try await dependencies.preview(source), from: source)
        } catch {
            guard self.source == source else { return }
            isWorking = false
            if isCode {
                errorMessage = InviteText.failure(error)
            } else {
                step = .stopped(message: InviteText.failure(error), canRetry: !InviteText.isFinal(error))
            }
            return
        }
        // Closed, or another invite was opened, in the meantime.
        guard self.source == source else { return }
        isWorking = false
        step = next
    }

    func accept() async {
        guard case .ask(let invite) = step, let source, !isWorking else { return }
        isWorking = true
        errorMessage = nil
        do {
            try await dependencies.accept(source)
        } catch {
            guard self.source == source else { return }
            isWorking = false
            if (error as? EdgeFunctionsClient.HTTPError)?.status == 409 {
                // They are in the family: an earlier try got through.
                step = .joined(invite)
            } else if InviteText.isFinal(error) {
                step = .stopped(message: InviteText.failure(error), canRetry: false)
            } else {
                errorMessage = InviteText.failure(error)
            }
            return
        }
        guard self.source == source else { return }
        isWorking = false
        step = .joined(invite)
        await dependencies.askForNotifications()
    }

    /// Declined, finished, or signed out. An invite that wasn't accepted stays open.
    func close() {
        source = nil
        code = ""
        errorMessage = nil
        isWorking = false
        step = .closed
    }
}
