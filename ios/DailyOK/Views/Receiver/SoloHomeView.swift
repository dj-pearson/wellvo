import SwiftUI
import UserNotifications

/// Home for someone who checks in for themselves: the receiver's check-in screen
/// with their schedule and friends on it.
struct SoloHomeView: View {
    @StateObject private var viewModel = SoloHomeViewModel()
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ReceiverHomeView(solo: viewModel)
            .task { await viewModel.load() }
            .task {
                // Never asked: setup was left before its last step, or this is a new
                // phone. Without notifications no reminder arrives, and the friends
                // are alerted for nothing. The banner covers only a refusal.
                if await PushNotificationService.shared.checkPermissionStatus() == .notDetermined {
                    _ = try? await PushNotificationService.shared.requestPermission()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // A friend may have accepted, or the plan ended, in the meantime.
                if phase == .active { Task { await viewModel.load() } }
            }
            .onChange(of: viewModel.hasLeft) { _, hasLeft in
                guard hasLeft else { return }
                appState.selectedTab = .dashboard
                appState.familyMode = .family
            }
    }
}

/// Above the check-in button, and only when a missed check-in would reach nobody.
struct SoloAlertBanner: View {
    @ObservedObject var viewModel: SoloHomeViewModel

    var body: some View {
        if let state = viewModel.alertState, case .nobody(let reasons) = state {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.title)
                            .font(.headline)
                        Text(state.detail ?? "")
                            .font(.body)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                .accessibilityElement(children: .combine)

                ForEach(SoloSheet.fixes(for: reasons)) { sheet in
                    Button {
                        viewModel.sheet = sheet
                    } label: {
                        Text(label(for: sheet))
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(DailyOKColor.green700)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.systemBackground))
            )
        }
    }

    private func label(for sheet: SoloSheet) -> LocalizedStringKey {
        switch sheet {
        case .friends: return "Manage friends"
        case .schedule: return "Check-in settings"
        case .settings: return "Account and settings"
        }
    }
}

/// The schedule, who is told, and the way to change both.
struct SoloHomeCard: View {
    @ObservedObject var viewModel: SoloHomeViewModel
    /// The check-in screen above reads the schedule on its own.
    private let onChanged: () -> Void
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var authViewModel: AuthViewModel

    init(viewModel: SoloHomeViewModel, onChanged: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onChanged = onChanged
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your check-ins")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            if let settings = viewModel.snapshot?.settings {
                Label(SoloText.schedule(settings), systemImage: "clock")
            } else if viewModel.loadFailed || viewModel.snapshot != nil {
                Label("Your schedule couldn't be loaded.", systemImage: "clock")
            }

            // The banner above says it when nobody would be alerted.
            if let state = viewModel.alertState {
                switch state {
                case .nobody:
                    EmptyView()
                case .friends, .unknown:
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.title)
                            if let detail = state.detail {
                                Text(detail)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: "person.2")
                    }
                }
            }

            Divider()
            row("Friends", systemImage: "person.2.badge.plus", sheet: .friends)
                .disabled(viewModel.snapshot == nil)
            row("Check-in settings", systemImage: "slider.horizontal.3", sheet: .schedule)
                .disabled(viewModel.snapshot == nil)
            row("Account and settings", systemImage: "gearshape", sheet: .settings)
        }
        .font(.body)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(style: .thin, radius: DailyOKGlass.radiusMedium, elevation: DailyOKElevation.level2)
        .sheet(item: $viewModel.sheet, onDismiss: {
            // Loading the check-in screen would set the reminder that leaving cancelled.
            guard !viewModel.hasLeft else { return }
            Task { await viewModel.load() }
            onChanged()
        }) { sheet in
            content(for: sheet)
                .environmentObject(appState)
                .environmentObject(authViewModel)
        }
    }

    private func row(_ title: LocalizedStringKey, systemImage: String, sheet: SoloSheet) -> some View {
        Button {
            viewModel.sheet = sheet
        } label: {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Color.primary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func content(for sheet: SoloSheet) -> some View {
        switch sheet {
        case .friends:
            if let familyId = viewModel.snapshot?.family.id {
                NavigationStack {
                    FamilyViewersScreen(familyId: familyId, audience: .friends, notice: alertsOffNotice)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { viewModel.sheet = nil }
                            }
                        }
                }
            }
        case .schedule:
            NavigationStack {
                SoloScheduleView(viewModel: viewModel)
            }
        case .settings:
            SettingsView(onDone: { viewModel.sheet = nil })
        }
    }

    /// The friends screen doesn't know about the alerts switch.
    private var alertsOffNotice: String? {
        guard viewModel.snapshot?.settings?.escalationEnabled == false else { return nil }
        return String(localized: "You turned alerts off, so your friends won't be alerted. Turn them on in Check-in settings.", comment: "Friends screen: the alerts switch is off")
    }
}
