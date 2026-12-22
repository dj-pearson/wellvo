import SwiftUI

/// First screen for a signed-in user who belongs to no family yet.
///
/// Before this existed, such a user fell straight through to the owner's tabs:
/// an empty dashboard whose "Get Started" needed an owner role they did not
/// have (owner setup was unreachable), and, for a receiver whose invite had
/// not matched, owner screens they should never see. Setup has three starts,
/// so ask:
///   * "I was invited": enter the setup code from the text.
///   * "For someone else": owner onboarding (create the family, invite the
///     first receiver).
///   * "For myself": the user checks in, and friends get the alerts.
struct GetStartedChoiceView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var authViewModel: AuthViewModel
    @State private var showSignOutConfirm = false
    @State private var showDeleteAccount = false

    var body: some View {
        ZStack {
            AmbientBackground(tone: .calm)

            // Three choices don't fit a small phone at the largest text sizes.
            ViewThatFits(in: .vertical) {
                choices
                ScrollView { choices }
            }
        }
        .confirmationDialog("Sign out of Daily OK?", isPresented: $showSignOutConfirm, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                Task { await authViewModel.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .accountDeletion(.noFamily, isPresented: $showDeleteAccount)
    }

    private var choices: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 8) {
                Text("Welcome to Daily OK")
                    .font(.largeTitle.weight(.bold))
                    .multilineTextAlignment(.center)
                Text("How will you use it?")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 12) {
                choiceButton(
                    title: "I was invited",
                    subtitle: "Someone sent me a text with a setup code",
                    icon: "envelope.open.fill"
                ) {
                    appState.showPairingCodeEntry = true
                }

                choiceButton(
                    title: "For someone else",
                    subtitle: "A parent, grandparent, teen or friend checks in, and you get the alerts",
                    icon: "person.2.fill"
                ) {
                    appState.isOnboarding = true
                }

                choiceButton(
                    title: "For myself",
                    subtitle: "I check in each day, and a friend is told if I miss one",
                    icon: "person.fill.checkmark"
                ) {
                    appState.isSettingUpSolo = true
                }
            }
            .padding(.horizontal, 24)

            Spacer()

            Button("Sign out") { showSignOutConfirm = true }
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Delete account", role: .destructive) { showDeleteAccount = true }
                .font(.footnote)
                .padding(.bottom, 16)
        }
    }

    private func choiceButton(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(DailyOKColor.green600)
                    .frame(width: 40)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding()
            .frame(minHeight: 72)
            .glassCard(style: .thin, radius: DailyOKGlass.radiusMedium, elevation: DailyOKElevation.level2)
        }
        .buttonStyle(.pressable)
    }
}
