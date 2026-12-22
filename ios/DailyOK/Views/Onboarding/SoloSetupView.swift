import SwiftUI

/// 'For myself' setup: when to check in, who is told, and notifications.
struct SoloSetupView: View {
    @StateObject private var viewModel: SoloSetupViewModel
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var authViewModel: AuthViewModel

    init(currentName: String?) {
        _viewModel = StateObject(wrappedValue: SoloSetupViewModel(currentName: currentName))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch viewModel.step {
                case .schedule:
                    scheduleStep
                case .friend:
                    if let familyId = viewModel.familyId {
                        SoloFriendStep(familyId: familyId) { viewModel.continueFromFriends() }
                    }
                case .notifications:
                    notificationsStep
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Once the family is solo there is a home to go to, not a choice.
                    if viewModel.step != .schedule {
                        Button("Back") { viewModel.goBack() }
                    } else if viewModel.familyId == nil {
                        Button("Cancel") { appState.isSettingUpSolo = false }
                            .disabled(viewModel.isLoading)
                    }
                }
            }
        }
        .onChange(of: viewModel.savedName) { _, name in
            if let name { authViewModel.currentUser?.displayName = name }
        }
        .onChange(of: viewModel.familyId) { _, familyId in
            // The server has it from here on. If the app is closed before the last
            // step, the next launch opens their check-in button.
            if familyId != nil { appState.open(UserHome(role: .owner, familyMode: .solo)) }
        }
    }

    // MARK: - Steps

    private var scheduleStep: some View {
        Form {
            Section {
                Text("We'll remind you to check in once a day. If you miss one, we alert your friends.")
            }
            if viewModel.asksForName {
                Section {
                    TextField("Your name", text: $viewModel.name)
                        .textContentType(.name)
                } header: {
                    Text("Your name")
                } footer: {
                    Text("Your friends see this name in an alert.")
                }
            }
            Section("When should we remind you?") {
                DatePicker("Every day at", selection: $viewModel.checkinTime, displayedComponents: .hourAndMinute)
            }
            if let errorMessage = viewModel.errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.body.weight(.semibold))
                }
            }
            Section {
                Button {
                    Task { await viewModel.start() }
                } label: {
                    HStack {
                        Text("Continue")
                            .fontWeight(.semibold)
                        Spacer()
                        if viewModel.isLoading { ProgressView() }
                    }
                }
                .disabled(viewModel.isLoading)
            }
        }
        .navigationTitle("Check in for myself")
        .announce(viewModel.errorMessage) { $0 }
    }

    private var notificationsStep: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "bell.badge.fill")
                    .font(.largeTitle)
                    .foregroundStyle(DailyOKColor.green700)
                    .accessibilityHidden(true)
                Text("Turn on notifications")
                    .font(.title.weight(.bold))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("The daily reminder is a notification. Without it, you could miss a check-in and your friends could be alerted for nothing.")
                    .font(.body)
                    .multilineTextAlignment(.center)

                if viewModel.notificationDenied {
                    Text("Notifications are off. You can turn them on in Settings.")
                        .font(.body.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DailyOKColor.green700)
                    .controlSize(.large)
                    Button("Continue without notifications") { finish() }
                        .controlSize(.large)
                } else {
                    Button("Turn On") {
                        Task {
                            if await viewModel.requestNotifications() { finish() }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DailyOKColor.green700)
                    .controlSize(.large)
                }
            }
            .padding(24)
            .readableContentWidth()
        }
    }

    private func finish() {
        appState.open(UserHome(role: .owner, familyMode: .solo))
        appState.isSettingUpSolo = false
    }
}

/// Asks for at least one friend. Going on without one takes a second, plain answer.
private struct SoloFriendStep: View {
    @StateObject private var viewModel: FamilyViewersViewModel
    let onContinue: () -> Void
    @State private var confirmsSkip = false

    init(familyId: UUID, onContinue: @escaping () -> Void) {
        _viewModel = StateObject(wrappedValue: FamilyViewersViewModel(familyId: familyId))
        self.onContinue = onContinue
    }

    /// Someone has joined, or has at least been invited.
    private var hasFriend: Bool {
        guard let list = viewModel.list else { return false }
        return !list.viewers.isEmpty || !list.invites.isEmpty
    }

    var body: some View {
        FamilyViewersView(viewModel: viewModel, audience: .friends)
            .safeAreaInset(edge: .bottom) {
                Button {
                    if hasFriend { onContinue() } else { confirmsSkip = true }
                } label: {
                    Text(hasFriend ? "Continue" : "Continue without a friend")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(DailyOKColor.green700)
                .disabled(viewModel.isWorking)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(.bar)
            }
            .alert("Nobody will be alerted", isPresented: $confirmsSkip) {
                Button("Add a Friend", role: .cancel) {}
                Button("Continue Anyway") { onContinue() }
            } message: {
                Text("Without a friend, nobody is told if you miss a check-in. You can add one later from your home screen.")
            }
    }
}
