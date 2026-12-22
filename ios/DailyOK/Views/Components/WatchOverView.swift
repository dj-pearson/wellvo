import SwiftUI

/// Everyone this user gets alerts about, with a way to call them.
struct WatchOverView: View {
    @ObservedObject var viewModel: WatchOverViewModel

    var body: some View {
        List {
            if viewModel.failed {
                failedSection
            } else if let people = viewModel.people {
                if people.isEmpty {
                    Text("Nobody yet. When someone invites you to get their alerts, they'll be listed here.")
                }
                ForEach(viewModel.ordered) { person in
                    WatchedPersonRow(
                        person: person,
                        lastCheckIn: viewModel.lastCheckIns[person.id],
                        isAlert: person.userId == viewModel.alertAbout
                    )
                }
            } else {
                ProgressView()
            }
        }
        .readableContentWidth()
        .scrollContentBackground(.hidden)
        .background(AmbientBackground(tone: .neutral))
        .navigationTitle("Who you watch over")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var failedSection: some View {
        Section {
            Text("We couldn't load who you watch over. Check your connection. If you're worried about someone, call them from your contacts.")
            Button("Try Again") { Task { await viewModel.load() } }
        }
    }
}

private struct WatchedPersonRow: View {
    let person: WatchedPerson
    let lastCheckIn: WatchOverViewModel.LastCheckIn?
    let isAlert: Bool

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                if isAlert {
                    Label("You got an alert about", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.red)
                }
                Text(verbatim: person.name)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if person.familyName != person.name {
                    Text(verbatim: person.familyName)
                        .foregroundStyle(.secondary)
                }
                lastCheckInText
                ContactQuickActions(name: person.name, phone: person.phone)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var lastCheckInText: some View {
        switch lastCheckIn {
        case .at(let date): Text("Last check-in: \(WatchOver.describe(date))")
        case .never: Text("No check-ins yet")
        case nil: EmptyView()
        }
    }
}

/// The list on its own, from a menu or a settings screen.
struct WatchOverScreen: View {
    @StateObject private var viewModel = WatchOverViewModel()

    var body: some View {
        WatchOverView(viewModel: viewModel)
            .task { await viewModel.load() }
    }
}

// MARK: - Ways in

/// For a settings list inside a NavigationStack.
struct WatchOverSection: View {
    var body: some View {
        Section {
            NavigationLink {
                WatchOverScreen()
            } label: {
                Label("Who you watch over", systemImage: "eye")
            }
            NavigationLink {
                EnterInviteCodeView()
            } label: {
                Label("Enter an invite code", systemImage: "number")
            }
        }
    }
}

enum WatchOverSheet: String, Identifiable {
    case people, code
    var id: String { rawValue }
}

/// For the check-in screen's menu.
struct WatchOverMenu: View {
    @Binding var sheet: WatchOverSheet?

    var body: some View {
        Button { sheet = .people } label: { Label("Who you watch over", systemImage: "eye") }
        Button { sheet = .code } label: { Label("Enter an invite code", systemImage: "number") }
    }
}

struct WatchOverSheetView: View {
    let sheet: WatchOverSheet
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch sheet {
                case .people: WatchOverScreen()
                case .code: EnterInviteCodeView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Over any home

/// Opens a pending invite link and a tapped alert over whichever home the user has.
@MainActor
struct WatchOverPresenter: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var authViewModel: AuthViewModel
    @ObservedObject private var inbox = AlertTapInbox.shared
    @StateObject private var invite = AcceptInviteViewModel()
    @StateObject private var watchOver = WatchOverViewModel()

    private enum Presented: String, Identifiable {
        case alert, invite
        var id: String { rawValue }
    }

    /// The alert first: it may be about someone who needs help now. Nothing shows over
    /// the biometric lock.
    private var presented: Presented? {
        guard authViewModel.authState == .authenticated, !authViewModel.biometricLocked else { return nil }
        if watchOver.isAlertOpen { return .alert }
        return invite.isShowing ? .invite : nil
    }

    private var isSignedIn: Bool { authViewModel.authState == .authenticated }

    private var linkToAsk: String? {
        guard isSignedIn else { return nil }
        return InviteStep.linkToAsk(
            role: appState.currentUserRole,
            resolution: appState.roleResolution,
            token: appState.pendingInviteToken
        )
    }

    private var tapToOpen: AlertTap? {
        isSignedIn && appState.currentUserRole != nil ? inbox.pending : nil
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { presented }, set: { if $0 == nil { closed() } })) { sheet in
                switch sheet {
                case .alert: alertSheet
                case .invite: AcceptInviteView(viewModel: invite) { invite.close() }
                }
            }
            .onChange(of: linkToAsk, initial: true) { _, token in
                guard let token else { return }
                appState.pendingInviteToken = nil
                Task { await invite.openLink(token) }
            }
            .onChange(of: tapToOpen, initial: true) { _, tap in
                guard let tap, let role = appState.currentUserRole else { return }
                inbox.pending = nil
                Task { await watchOver.open(tap, role: role) }
            }
            .onChange(of: authViewModel.authState) { _, state in
                guard state == .unauthenticated else { return }
                inbox.pending = nil
                invite.close()
                watchOver.close()
            }
    }

    private var alertSheet: some View {
        NavigationStack {
            WatchOverView(viewModel: watchOver)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { watchOver.close() }
                    }
                }
        }
    }

    /// Swiped away. The lock closing the sheet is not that: it opens again after.
    private func closed() {
        guard !authViewModel.biometricLocked else { return }
        if watchOver.isAlertOpen { watchOver.close() } else { invite.close() }
    }
}
