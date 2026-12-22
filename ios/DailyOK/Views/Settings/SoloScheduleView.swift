import SwiftUI

/// A solo user's own check-in time, pause and alerts switch, and the way out.
struct SoloScheduleView: View {
    @ObservedObject var viewModel: SoloHomeViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var time = Date()
    @State private var paused = false
    @State private var alertsOn = true
    @State private var isLoaded = false
    @State private var confirmsLeaving = false

    init(viewModel: SoloHomeViewModel) {
        self.viewModel = viewModel
    }

    var body: some View {
        Form {
            if isLoaded {
                Section {
                    DatePicker("Every day at", selection: $time, displayedComponents: .hourAndMinute)
                    Toggle("Pause my check-ins", isOn: $paused)
                } footer: {
                    if paused {
                        Text("While paused, you get no reminders and nobody will be alerted. If a check-in is already waiting for you, it still counts.")
                    }
                }
                Section {
                    Toggle("Alert my friends if I miss a check-in", isOn: $alertsOn)
                } footer: {
                    if !alertsOn {
                        Text("With this off, nobody will be alerted if you miss a check-in.")
                    }
                }
            } else {
                Section {
                    Text("Your schedule couldn't be loaded. Check your connection.")
                    Button("Try Again") {
                        Task {
                            await viewModel.load()
                            fill()
                        }
                    }
                }
            }

            if let errorMessage = viewModel.errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.body.weight(.semibold))
                }
            }

            Section {
                Button("Stop checking in for myself", role: .destructive) { confirmsLeaving = true }
                    .disabled(viewModel.isWorking || viewModel.snapshot == nil)
            } footer: {
                Text(viewModel.leaveWarning)
            }
        }
        .navigationTitle("Check-in settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .disabled(viewModel.isWorking)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task {
                        let saved = await viewModel.save(
                            time: CheckinTimeFormat.string(from: time), paused: paused, alertsOn: alertsOn
                        )
                        if saved { dismiss() }
                    }
                }
                .disabled(!isLoaded || viewModel.isWorking)
            }
        }
        .announce(viewModel.errorMessage) { $0 }
        .alert("Stop checking in for yourself?", isPresented: $confirmsLeaving) {
            Button("Stop", role: .destructive) {
                Task { await viewModel.leave() }
            }
            Button("Keep Checking In", role: .cancel) {}
        } message: {
            Text(viewModel.leaveWarning)
        }
        .onAppear {
            viewModel.errorMessage = nil
            if !isLoaded { fill() }
        }
    }

    private func fill() {
        guard let settings = viewModel.snapshot?.settings,
              let current = CheckinTimeFormat.date(from: settings.checkinTime) else { return }
        time = current
        paused = settings.schedulePaused
        alertsOn = settings.escalationEnabled
        isLoaded = true
    }
}
