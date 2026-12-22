import SwiftUI

/// Asks someone who already uses the app whether to accept an invite.
struct AcceptInviteView: View {
    @ObservedObject var viewModel: AcceptInviteViewModel
    let onClose: () -> Void
    @EnvironmentObject private var appState: AppState
    /// Kept here because closing resets the view model before this view goes away.
    @State private var hasJoined = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                content
                if let errorMessage = viewModel.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
            .readableContentWidth()
        }
        .background(AmbientBackground(tone: .neutral))
        .interactiveDismissDisabled(viewModel.isWorking)
        .onChange(of: viewModel.hasJoined) { _, joined in
            if joined { hasJoined = true }
        }
        .onDisappear(perform: refreshHome)
    }

    @ViewBuilder
    private var content: some View {
        switch viewModel.step {
        case .closed:
            EmptyView()
        case .enterCode:
            codeEntry
        case .checking:
            heading("Opening your invite")
            ProgressView()
        case .ask(let invite):
            headingText(InviteText.title(invite))
            Text(InviteText.body(invite))
            primaryButton("Accept") { await viewModel.accept() }
            closeButton("Not now")
        case .stopped(let message, let canRetry):
            heading("Invite not accepted")
            Text(message)
            if canRetry {
                primaryButton("Try Again") { await viewModel.retry() }
            }
            closeButton("Done")
        case .joined(let invite):
            heading("You're connected!")
            Text(InviteText.joined(invite))
            closeButton("Done")
        }
    }

    @ViewBuilder
    private var codeEntry: some View {
        heading("Enter an invite code")
        Text("Enter the 6-digit code from the text message you were sent. We'll show you what it's for before you accept.")
        SegmentedCodeField(code: $viewModel.code)
            .disabled(viewModel.isWorking)
            .frame(maxWidth: .infinity)
        primaryButton("Continue") { await viewModel.submitCode() }
            .disabled(viewModel.code.count != 6 || viewModel.isWorking)
    }

    private func heading(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.title2.weight(.bold))
            .accessibilityAddTraits(.isHeader)
    }

    /// Already localized.
    private func headingText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.title2.weight(.bold))
            .accessibilityAddTraits(.isHeader)
    }

    private func primaryButton(_ title: LocalizedStringKey, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Text(title)
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(DailyOKColor.green700)
        .disabled(viewModel.isWorking)
    }

    private func closeButton(_ title: LocalizedStringKey) -> some View {
        Button(action: onClose) {
            Text(title)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(viewModel.isWorking)
    }

    /// An invite to check in changes a viewer's home. The server says what it is now.
    private func refreshHome() {
        guard hasJoined else { return }
        Task {
            if let home = try? await FamilyService.shared.getCurrentHome() { appState.open(home) }
        }
    }
}

/// The code entry on its own, from a menu or a settings screen.
struct EnterInviteCodeView: View {
    @StateObject private var viewModel = AcceptInviteViewModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AcceptInviteView(viewModel: viewModel) { dismiss() }
            .navigationTitle("Invite code")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if viewModel.step == .closed { viewModel.enterCode() }
            }
    }
}
