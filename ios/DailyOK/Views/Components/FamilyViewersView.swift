import SwiftUI

/// Whom the viewers screen is about. Only the words differ.
enum ViewerAudience {
    /// Friends of someone who checks in for themselves.
    case friends
    /// Viewers in a family where someone else checks in.
    case family

    var title: String {
        switch self {
        case .friends: return String(localized: "Friends", comment: "Viewers screen title, For myself")
        case .family: return String(localized: "People who get alerts", comment: "Viewers screen title, family")
        }
    }

    var intro: String {
        switch self {
        case .friends:
            return String(localized: "If you miss a check-in, we alert the friends listed here. They need the Daily OK app, and they don't check in themselves.", comment: "Viewers screen explanation, For myself")
        case .family:
            return String(localized: "If a check-in is missed and you don't answer, we alert the people listed here. They need the Daily OK app, and they don't check in themselves.", comment: "Viewers screen explanation, family")
        }
    }

    /// Shown while nobody has joined. For a family the owner is still alerted.
    func emptyWarning(hasInvites: Bool) -> String {
        switch self {
        case .friends:
            return hasInvites
                ? String(localized: "Nobody will be alerted if you miss a check-in until your friend accepts the invite.", comment: "Viewers screen, For myself: only open invites")
                : String(localized: "Nobody will be alerted if you miss a check-in. Add at least one friend.", comment: "Viewers screen, For myself: no friends")
        case .family:
            return String(localized: "Only you are alerted when a check-in is missed.", comment: "Viewers screen, family: no viewers")
        }
    }

    var addTitle: String {
        switch self {
        case .friends: return String(localized: "Add a friend", comment: "Viewers screen: invite form, For myself")
        case .family: return String(localized: "Add someone", comment: "Viewers screen: invite form, family")
        }
    }
}

/// Lists, invites and removes the people who are told about a missed check-in.
/// Needs a NavigationStack around it. The host owns the view model when it needs
/// the list too; otherwise use `FamilyViewersScreen`.
struct FamilyViewersView: View {
    @ObservedObject var viewModel: FamilyViewersViewModel
    private let audience: ViewerAudience
    /// Something else that stops alerts, such as the alerts switch being off.
    private let notice: String?

    @State private var viewerToRemove: FamilyViewer?
    @State private var inviteToCancel: ViewerInvite?

    init(viewModel: FamilyViewersViewModel, audience: ViewerAudience, notice: String? = nil) {
        self.viewModel = viewModel
        self.audience = audience
        self.notice = notice
    }

    var body: some View {
        List {
            Section {
                Text(audience.intro)
                    .font(.body)
                if let notice {
                    warningRow(notice)
                }
                if let list = viewModel.list, list.viewers.isEmpty {
                    warningRow(audience.emptyWarning(hasInvites: !list.invites.isEmpty))
                }
            }

            if let errorMessage = viewModel.errorMessage {
                Section {
                    warningRow(errorMessage)
                    if viewModel.list == nil {
                        Button("Try Again") { Task { await viewModel.load() } }
                            .disabled(viewModel.isLoading)
                    }
                }
            }

            if let list = viewModel.list {
                peopleSection(list)
                invitesSection(list)
                addSection(list)
            } else if viewModel.isLoading {
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .readableContentWidth()
        .scrollContentBackground(.hidden)
        .background(AmbientBackground(tone: .neutral))
        .navigationTitle(audience.title)
        .task { await viewModel.load() }
        .refreshable { await viewModel.load() }
        .announce(viewModel.errorMessage) { $0 }
        .inviteComposer(item: $viewModel.pendingInvite) { sent in
            viewModel.composerFinished(sent: sent)
        }
        .alert(
            "Remove",
            isPresented: Binding(
                get: { viewerToRemove != nil },
                set: { if !$0 { viewerToRemove = nil } }
            ),
            presenting: viewerToRemove
        ) { viewer in
            Button("Remove", role: .destructive) {
                Task { await viewModel.remove(viewer) }
            }
            Button("Keep", role: .cancel) {}
        } message: { viewer in
            Text("\(displayName(viewer.name)) will no longer be alerted about a missed check-in.")
        }
        .alert(
            "Cancel Invite",
            isPresented: Binding(
                get: { inviteToCancel != nil },
                set: { if !$0 { inviteToCancel = nil } }
            ),
            presenting: inviteToCancel
        ) { invite in
            Button("Cancel Invite", role: .destructive) {
                Task { await viewModel.revoke(invite) }
            }
            Button("Keep", role: .cancel) {}
        } message: { invite in
            Text("The link and setup code for \(displayName(invite.name)) will stop working.")
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private func peopleSection(_ list: FamilyViewerList) -> some View {
        if !list.viewers.isEmpty {
            Section("Getting alerts") {
                ForEach(list.viewers) { viewer in
                    HStack {
                        Text(displayName(viewer.name))
                        Spacer()
                        Button("Remove", role: .destructive) { viewerToRemove = viewer }
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                            .accessibilityLabel(Text("Remove \(displayName(viewer.name))"))
                    }
                }
                .disabled(viewModel.isWorking)
            }
        }
    }

    @ViewBuilder
    private func invitesSection(_ list: FamilyViewerList) -> some View {
        if !list.invites.isEmpty {
            Section {
                ForEach(list.invites) { invite in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(displayName(invite.name))
                        if let code = invite.pairingCode {
                            Text("Setup code: \(code)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 24) {
                            if invite.inviteMessage != nil, invite.phone != nil {
                                Button("Send Again") { viewModel.resend(invite) }
                            }
                            Button("Cancel Invite", role: .destructive) { inviteToCancel = invite }
                        }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                    }
                }
                .disabled(viewModel.isWorking)
            } header: {
                Text("Invited, not joined yet")
            } footer: {
                Text("They aren't alerted until they accept.")
            }
        }
    }

    @ViewBuilder
    private func addSection(_ list: FamilyViewerList) -> some View {
        if list.full {
            Section {
                NavigationLink("View Plans") { SubscriptionView() }
            } footer: {
                Text(limitText(list))
            }
        } else {
            Section {
                TextField("Name", text: $viewModel.name)
                    .textContentType(.name)
                TextField("Phone number", text: $viewModel.phone)
                    .keyboardType(.phonePad)
                Button {
                    Task { await viewModel.sendInvite() }
                } label: {
                    HStack {
                        Text("Send Invite")
                        Spacer()
                        if viewModel.isWorking { ProgressView() }
                    }
                }
                .disabled(!viewModel.canInvite)
            } header: {
                Text(audience.addTitle)
            } footer: {
                Text("\(limitText(list)) The invite is a text message from your phone.")
            }
        }
    }

    // MARK: - Pieces

    private func warningRow(_ text: String) -> some View {
        Label {
            Text(text)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }

    private func limitText(_ list: FamilyViewerList) -> String {
        guard list.maxViewers > 0 else {
            return String(localized: "Your plan doesn't include anyone else getting alerts.", comment: "Viewers screen: the plan allows nobody")
        }
        let used = list.viewers.count + list.invites.count
        return String(localized: "\(used) of \(list.maxViewers) used on your plan, counting open invites.", comment: "Viewers screen: places used, places on the plan")
    }

    private func displayName(_ name: String?) -> String {
        guard let name, !name.isEmpty else {
            return String(localized: "Someone without a name", comment: "Viewers screen: the person has no name")
        }
        return name
    }
}

/// `FamilyViewersView` with its own view model, for opening from a list or a sheet.
struct FamilyViewersScreen: View {
    @StateObject private var viewModel: FamilyViewersViewModel
    private let audience: ViewerAudience
    private let notice: String?

    init(familyId: UUID, audience: ViewerAudience, notice: String? = nil) {
        _viewModel = StateObject(wrappedValue: FamilyViewersViewModel(familyId: familyId))
        self.audience = audience
        self.notice = notice
    }

    var body: some View {
        FamilyViewersView(viewModel: viewModel, audience: audience, notice: notice)
    }
}

/// The way from the Family tab to the viewers of a family where someone else checks in.
struct FamilyViewersLinkSection: View {
    /// nil until the family has loaded.
    let familyId: UUID?

    var body: some View {
        if let familyId {
            Section {
                NavigationLink {
                    FamilyViewersScreen(familyId: familyId, audience: .family)
                } label: {
                    Label("People who get alerts", systemImage: "bell.badge")
                }
            } footer: {
                Text("Add or remove people who are told when a check-in is missed, and see invites they haven't accepted yet.")
            }
        }
    }
}
