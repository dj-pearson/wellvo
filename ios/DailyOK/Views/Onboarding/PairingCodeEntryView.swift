import SwiftUI

/// Allows a receiver to enter a 6-digit pairing code from their SMS
/// to bind this device (typically an iPad) to the family.
struct PairingCodeEntryView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State private var code = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var joinedSuccessfully = false
    /// What they joined as. A viewer gets alerts and doesn't check in.
    @State private var role: UserRole = .receiver
    // nil until the server tells us the real time — never assert a fabricated
    // "8:00 AM" the receiver might not actually be scheduled for (US-IOS112).
    @State private var checkinTimeDisplay: String?
    // Persist attempt/lockout state so backing out and reopening the screen can't
    // reset the 10-attempt / 15-minute lockout (matches AuthViewModel's approach).
    @AppStorage("dailyok.pairing.failedAttempts") private var failedAttempts = 0
    @AppStorage("dailyok.pairing.lockoutUntil") private var lockoutUntilEpoch: Double = 0

    private var lockoutUntil: Date? {
        lockoutUntilEpoch > 0 ? Date(timeIntervalSince1970: lockoutUntilEpoch) : nil
    }
    private var isLockedOut: Bool {
        if let until = lockoutUntil { return Date() < until }
        return false
    }

    var body: some View {
        ZStack {
            AmbientBackground(tone: joinedSuccessfully ? .calm : .neutral)

            VStack(spacing: 0) {
                // Back button on glass pill
                HStack {
                    Button {
                        appState.showPairingCodeEntry = false
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text("Back")
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DailyOKColor.green700)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassPill(style: .ultraThin)
                    }
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)

                Spacer()

                if joinedSuccessfully {
                    successView
                } else {
                    codeEntryView
                }

                Spacer()
            }
        }
    }

    // MARK: - Code Entry

    private var codeEntryView: some View {
        VStack(spacing: 24) {
            ZStack {
                Circle()
                    .fill(DailyOKColor.teal.opacity(0.4))
                    .frame(width: 120, height: 120)
                    .blur(radius: 28)
                Image(systemName: "ipad.and.iphone")
                    .font(.system(size: 60))
                    .foregroundStyle(
                        LinearGradient(colors: [DailyOKColor.green500, DailyOKColor.teal],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
            }

            Text("Set Up This Device")
                .font(.largeTitle)
                .fontWeight(.bold)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)

            Text("Enter the 6-digit code from the text message you received on your phone.")
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.horizontal, 32)

            SegmentedCodeField(code: $code, length: 6, onComplete: {
                Task { await submitCode() }
            }, autoFocus: !isLockedOut)
            .disabled(isLockedOut || isSubmitting)

            Text("\(code.count) of 6")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            if let error = errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Button {
                Task { await submitCode() }
            } label: {
                if isSubmitting {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else {
                    Text("Join Family")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(DailyOKColor.green500)
            .controlSize(.large)
            .disabled(code.count != 6 || isSubmitting || isLockedOut)
            .padding(.horizontal, 32)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 12)
        .glassCard(style: .regular, radius: DailyOKGlass.radiusLarge, elevation: DailyOKElevation.level3)
        .padding(.horizontal, 24)
    }

    // MARK: - Success

    private var successView: some View {
        VStack(spacing: 24) {
            ZStack {
                Circle()
                    .fill(DailyOKColor.green300.opacity(0.5))
                    .frame(width: 150, height: 150)
                    .blur(radius: 30)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 80))
                    .foregroundStyle(
                        LinearGradient(colors: [DailyOKColor.green400, DailyOKColor.green600],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    .symbolEffect(.bounce, value: joinedSuccessfully)
            }

            Text("You're All Set!")
                .font(.largeTitle)
                .fontWeight(.bold)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)

            successMessage
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.horizontal, 32)

            Button(role == .viewer ? "Done" : "Start Checking In") {
                Task {
                    // Joining by code has no notifications step, and without the
                    // permission neither the reminder nor the alert arrives. The
                    // system asks only once, so this is silent if it already did.
                    _ = try? await PushNotificationService.shared.requestPermission()
                    // This screen can also open for someone who already has a home
                    // (they signed in again to enter a code). Theirs comes first.
                    let home = (try? await FamilyService.shared.getCurrentUserRole()) ?? role
                    appState.showPairingCodeEntry = false
                    appState.isOnboarding = false
                    appState.currentUserRole = home
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(DailyOKColor.green500)
            .controlSize(.large)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 12)
        .glassCard(style: .regular, radius: DailyOKGlass.radiusLarge, elevation: DailyOKElevation.level3)
        .padding(.horizontal, 24)
    }

    private var successMessage: Text {
        if role == .viewer {
            return Text("We'll alert you if a daily check-in is missed.\nYou don't need to check in yourself.")
        }
        return Text(checkinTimeDisplay.map { "Your daily check-in is at **\($0)**.\nJust tap \"I'm OK\" when you get the notification." }
                    ?? "We'll remind you each day.\nJust tap \"I'm OK\" when you get the notification.")
    }

    // MARK: - Submit

    private func submitCode() async {
        guard code.count == 6, !isSubmitting else { return }

        // Honor an active, persisted lockout.
        if let lockoutEnd = lockoutUntil, Date() < lockoutEnd {
            let remaining = Int(lockoutEnd.timeIntervalSinceNow / 60) + 1
            errorMessage = String(localized: "Too many failed attempts. Try again in \(remaining) minute\(remaining == 1 ? "" : "s").")
            return
        }
        // A lapsed lockout resets the counter for a fresh run of attempts.
        if lockoutUntilEpoch > 0 {
            lockoutUntilEpoch = 0
            failedAttempts = 0
        }

        // Set the submitting state BEFORE the backoff sleep so the spinner shows
        // during the wait — otherwise the tap looks ignored and gets mashed.
        isSubmitting = true
        errorMessage = nil

        // Exponential backoff delay between attempts.
        if failedAttempts > 0 {
            let delay = min(pow(2.0, Double(failedAttempts - 1)), 16.0)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }

        // The submit runs on a Task not tied to this view's lifecycle, and the
        // backoff above can sleep up to 16s. If the user tapped Back during the
        // wait (or the redeem below), don't submit or mutate the persisted
        // attempt/lockout state for a screen they've already left.
        guard appState.showPairingCodeEntry else {
            isSubmitting = false
            return
        }

        do {
            let response = try await FamilyService.shared.redeemPairingCode(code)
            guard appState.showPairingCodeEntry else {
                isSubmitting = false
                return
            }

            if let error = response.error {
                failedAttempts += 1
                if failedAttempts >= 10 {
                    lockoutUntilEpoch = Date().addingTimeInterval(15 * 60).timeIntervalSince1970
                    errorMessage = String(localized: "Too many failed attempts. Try again in 15 minutes.")
                } else {
                    errorMessage = String(localized: "\(error) (\(10 - failedAttempts) attempts remaining)")
                }
            } else if response.success == true {
                failedAttempts = 0
                lockoutUntilEpoch = 0
                role = UserRole(joinedAs: response.role)
                if let time = response.checkinTime {
                    checkinTimeDisplay = formatCheckinTimeForDisplay(time)
                }
                if reduceMotion {
                    joinedSuccessfully = true
                } else {
                    withAnimation { joinedSuccessfully = true }
                }
            } else {
                errorMessage = String(localized: "Something went wrong. Please try again.")
            }
        } catch let error as EdgeFunctionsClient.HTTPError {
            // Same as the success path: a screen the user already left must not
            // change the persisted attempt / lockout state.
            guard appState.showPairingCodeEntry else {
                isSubmitting = false
                return
            }
            // The server answered. Every non-2xx used to read "Could not
            // connect", so a mistyped code looked like a network fault.
            switch error.status {
            case 429:
                // Server-side lockout (durable, per user / per IP). Mirror it.
                let wait = error.retryAfter ?? 15 * 60
                lockoutUntilEpoch = Date().addingTimeInterval(wait).timeIntervalSince1970
                let minutes = max(1, Int((wait / 60).rounded(.up)))
                errorMessage = String(localized: "Too many failed attempts. Try again in \(minutes) minute\(minutes == 1 ? "" : "s").")
            case 400:
                failedAttempts += 1
                if failedAttempts >= 10 {
                    lockoutUntilEpoch = Date().addingTimeInterval(15 * 60).timeIntervalSince1970
                    errorMessage = String(localized: "Too many failed attempts. Try again in 15 minutes.")
                } else {
                    errorMessage = error.serverMessage
                        ?? String(localized: "That code didn't work. Check it and try again.")
                }
            default:
                // e.g. 403 "This family has no free receiver slots…" — not the
                // receiver's typing, so it doesn't count as an attempt.
                errorMessage = error.serverMessage
                    ?? String(localized: "Something went wrong. Please try again.")
            }
        } catch {
            errorMessage = String(localized: "Could not connect. Please check your internet and try again.")
        }

        isSubmitting = false
    }

}
