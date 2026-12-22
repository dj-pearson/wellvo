import SwiftUI

/// Opened by the receiver's "I need help" button: choose what to ask for, then
/// see whether it reached anyone. Calling 911 stays on screen throughout.
/// Everything scrolls and wraps, so it holds up at the largest text size.
struct UrgentHelpView: View {
    @ObservedObject var viewModel: ReceiverViewModel
    @Environment(\.dismiss) private var dismiss
    /// Set when this device could not start a phone call (an iPad, for example).
    @State private var callFailed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch viewModel.urgentState {
                    case .idle:
                        choices
                    case .sending:
                        sending
                    case .sent:
                        sent
                    case .notSent(let kind, _):
                        notSent(kind)
                    }

                    if callFailed {
                        Text(String(localized: "This device can't make phone calls. Please use a phone.", comment: "Shown when a call could not be started"))
                            .font(.body.weight(.semibold))
                    }

                    Divider().padding(.vertical, 8)
                    emergency
                }
                .padding(20)
                .readableContentWidth()
            }
            .navigationTitle(String(localized: "I need help", comment: "Title of the receiver's urgent request sheet"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close", comment: "Closes the urgent request sheet")) { dismiss() }
                }
            }
        }
    }

    // MARK: - States

    @ViewBuilder
    private var choices: some View {
        Text(String(localized: "What do you need?", comment: "Urgent request sheet heading"))
            .font(.title2.weight(.bold))
            .accessibilityAddTraits(.isHeader)

        choiceButton(
            title: String(localized: "Call me", comment: "Urgent request: ask the family to phone"),
            detail: String(localized: "Ask your family to phone you.", comment: "Explains the Call me button"),
            systemImage: "phone.fill",
            kind: .callMe
        )
        choiceButton(
            title: String(localized: "I need help", comment: "Urgent request: tell the family help is needed"),
            detail: String(localized: "Tell your family you need help now.", comment: "Explains the I need help button"),
            systemImage: "exclamationmark.bubble.fill",
            kind: .needHelp
        )
    }

    @ViewBuilder
    private var sending: some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(viewModel.urgentState.title ?? "")
                .font(.title3.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
        callFamilyButton
    }

    @ViewBuilder
    private var sent: some View {
        result(systemImage: "checkmark.circle.fill", tint: DailyOKColor.green700)
        callFamilyButton
        actionButton(String(localized: "Done", comment: "Closes the urgent request sheet after it was sent"), systemImage: "checkmark") {
            dismiss()
        }
    }

    @ViewBuilder
    private func notSent(_ kind: UrgentRequestKind) -> some View {
        result(systemImage: "exclamationmark.triangle.fill", tint: .red)
        callFamilyButton
        actionButton(String(localized: "Retry", comment: "Sends the urgent request again"), systemImage: "arrow.clockwise") {
            send(kind)
        }
        actionButton(String(localized: "Ask for something else", comment: "Returns to the urgent request choices"), systemImage: "arrow.uturn.backward") {
            viewModel.resetUrgentRequest()
        }
    }

    private var emergency: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Daily OK is not an emergency service. In an emergency, call 911.", comment: "Disclaimer on the urgent request sheet"))
                .font(.body)
            actionButton(String(localized: "Call 911", comment: "Phones the emergency services"), systemImage: "phone.fill", tint: .red) {
                call(URL(string: "tel:911"))
            }
        }
    }

    // MARK: - Pieces

    private func result(systemImage: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: systemImage)
                .font(.largeTitle)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(viewModel.urgentState.title ?? "")
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(viewModel.urgentState.detail ?? "")
                .font(.body)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var callFamilyButton: some View {
        if let contact = viewModel.urgentContact, let url = contact.callURL {
            actionButton(
                String(localized: "Call \(contact.name)", comment: "Phones the family contact; the argument is their name"),
                systemImage: "phone.fill"
            ) {
                call(url)
            }
        } else {
            Text(String(localized: "Daily OK doesn't have a phone number for your family. Call them from your phone's contacts.", comment: "Shown when no family phone number is known"))
                .font(.body)
        }
    }

    private func choiceButton(title: String, detail: String, systemImage: String, kind: UrgentRequestKind) -> some View {
        Button {
            send(kind)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.title3.weight(.bold))
                    Text(detail).font(.body)
                }
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }

    private func actionButton(
        _ title: String,
        systemImage: String,
        tint: Color = DailyOKColor.green700,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(tint)
        .accessibilityLabel(title)
    }

    // MARK: - Actions

    private func send(_ kind: UrgentRequestKind) {
        callFailed = false
        DailyOKHaptics.medium()
        // Outlives this sheet: closing it must not cancel a request for help.
        // The background time lets it finish if the phone is locked meanwhile.
        Task {
            let taskId = UIApplication.shared.beginBackgroundTask(withName: "urgent-request")
            defer { if taskId != .invalid { UIApplication.shared.endBackgroundTask(taskId) } }
            await viewModel.sendUrgentRequest(kind)
            switch viewModel.urgentState {
            case .sent: DailyOKHaptics.success()
            case .notSent: DailyOKHaptics.error()
            case .idle, .sending: break
            }
            if viewModel.audioConfirmationEnabled, let spoken = viewModel.urgentState.announcement {
                CheckInAudio.confirm(spoken)
            }
        }
    }

    private func call(_ url: URL?) {
        guard let url else { return }
        UIApplication.shared.open(url) { success in
            callFailed = !success
        }
    }
}
