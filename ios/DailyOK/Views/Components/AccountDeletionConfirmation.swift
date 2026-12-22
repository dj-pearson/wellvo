import SwiftUI
import StoreKit

extension View {
    /// Asks for a typed confirmation, deletes the account, and says so if that failed.
    /// On success the person is signed out, which replaces the whole screen.
    ///
    /// The same for everyone: App Review Guideline 5.1.1(v) asks for account deletion
    /// inside the app from every app that lets people create an account.
    func accountDeletion(_ who: AccountDeletion, isPresented: Binding<Bool>) -> some View {
        modifier(AccountDeletionConfirmation(who: who, isPresented: isPresented))
    }
}

private struct AccountDeletionConfirmation: ViewModifier {
    let who: AccountDeletion
    @Binding var isPresented: Bool

    @EnvironmentObject private var authViewModel: AuthViewModel
    @ObservedObject private var subscriptionService = SubscriptionService.shared
    @State private var typed = ""
    @State private var showManageSubscriptions = false

    private var hasSubscription: Bool { subscriptionService.currentTier != .free }

    private var showsFailure: Binding<Bool> {
        Binding(
            get: { authViewModel.accountDeletionError != nil },
            set: { if !$0 { authViewModel.accountDeletionError = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .overlay { progress }
            .alert("Delete Account", isPresented: $isPresented) {
                confirmationActions
            } message: {
                // A single Text: alert messages only render Text reliably.
                Text(who.warning(hasSubscription: hasSubscription))
            }
            .alert("Something went wrong", isPresented: showsFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(authViewModel.accountDeletionError ?? "")
            }
            .manageSubscriptionsSheet(isPresented: $showManageSubscriptions)
    }

    @ViewBuilder
    private var confirmationActions: some View {
        TextField("Type DELETE to confirm", text: $typed)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
        Button("Delete Everything", role: .destructive) {
            DailyOKHaptics.warning()
            typed = ""
            Task { await authViewModel.deleteAccount() }
        }
        .disabled(!AccountDeletion.isConfirmed(typed))
        if hasSubscription {
            Button("Manage Subscription") {
                typed = ""
                showManageSubscriptions = true
            }
        }
        Button("Cancel", role: .cancel) { typed = "" }
    }

    /// Covers the screen, so nobody checks in or signs out halfway through.
    @ViewBuilder
    private var progress: some View {
        if authViewModel.isDeletingAccount {
            ZStack {
                Color(.systemBackground).opacity(0.8).ignoresSafeArea()
                ProgressView("Deleting your account")
            }
        }
    }
}
