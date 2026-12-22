import SwiftUI

/// The alert email switch, for an owner's or a viewer's settings list. The host needs
/// `.loadsAlertEmails(_:)` too: this shows nothing until the setting is known, and a
/// view that shows nothing can't start loading.
struct AlertEmailSection: View {
    @ObservedObject var viewModel: AlertEmailViewModel

    var body: some View {
        switch viewModel.phase {
        case .checking, .unavailable:
            EmptyView()
        case .failed:
            failedSection
        case .ready:
            switchSection
        }
    }

    private var switchSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { viewModel.isOn },
                set: { viewModel.setOn($0) }
            )) {
                Label("Alert Emails", systemImage: "envelope")
            }
            .tint(DailyOKColor.green500)
            .disabled(!viewModel.canChange)

            if let errorMessage = viewModel.errorMessage {
                Label {
                    Text(errorMessage)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("Email")
        } footer: {
            Text(viewModel.explanation)
        }
    }

    private var failedSection: some View {
        Section("Email") {
            Text("Your alert email setting couldn't be loaded.")
            Button("Try Again") { Task { await viewModel.load() } }
        }
    }
}

private struct AlertEmailLoader: ViewModifier {
    @ObservedObject var viewModel: AlertEmailViewModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task { await viewModel.load() }
            .onChange(of: scenePhase) { _, phase in
                // They may have used the link in an email to stop them.
                if phase == .active { Task { await viewModel.load() } }
            }
            .announce(viewModel.errorMessage) { $0 }
    }
}

extension View {
    /// Loads the alert email setting when this appears and when the app comes back.
    func loadsAlertEmails(_ viewModel: AlertEmailViewModel) -> some View {
        modifier(AlertEmailLoader(viewModel: viewModel))
    }
}
