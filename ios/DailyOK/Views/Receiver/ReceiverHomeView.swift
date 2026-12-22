import SwiftUI

struct ReceiverHomeView: View {
    /// Set for someone who checks in for themselves: adds their schedule and
    /// friends, and changes the words. When the button shows is the same for all.
    private let solo: SoloHomeViewModel?

    @StateObject private var viewModel = ReceiverViewModel()
    @EnvironmentObject var authViewModel: AuthViewModel
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("receiver.simpleModeOffered") private var simpleModeOffered = false
    @State private var showSimpleModeOffer = false
    @State private var buttonScale: CGFloat = 1.0
    @State private var isPulsing = false
    @State private var showCheckmark = false
    @State private var checkmarkScale: CGFloat = 0.0
    @State private var checkmarkOpacity: Double = 0.0
    @State private var showSignOutConfirmation = false
    @State private var showDeleteAccount = false
    @State private var showCelebration = false
    @State private var showHealthSharing = false
    @State private var watchOverSheet: WatchOverSheet?
    @State private var showUrgentHelp = false
    @ScaledMetric(relativeTo: .largeTitle) private var buttonDiameter: CGFloat = 200
    @ScaledMetric(relativeTo: .title) private var tapIconSize: CGFloat = 40
    @ScaledMetric(relativeTo: .title) private var tapTextSize: CGFloat = 28
    /// Width of the scroll view, measured so the check-in button can be capped
    /// to the screen at accessibility text sizes. 0 until first layout.
    @State private var availableWidth: CGFloat = 0

    init(solo: SoloHomeViewModel? = nil) {
        self.solo = solo
    }

    private var isKidMode: Bool {
        viewModel.receiverMode == .kid
    }

    /// Senior Simple Mode: extra-large, calm, high-contrast, low-clutter.
    private var isSimpleMode: Bool {
        viewModel.simpleMode
    }

    /// The scaled (and Simple Mode–enlarged) diameter, capped so it never runs
    /// past the screen: at AX5 the scaled 200pt is ~353pt and Simple Mode's
    /// x1.18 is ~416pt — wider than a 393pt iPhone.
    private var effectiveDiameter: CGFloat {
        let scaled = isSimpleMode ? buttonDiameter * 1.18 : buttonDiameter
        guard availableWidth > 0 else { return scaled }
        return max(120, min(scaled, availableWidth - 48))
    }

    /// The aurora halo, derived from the capped diameter and held inside the
    /// content width (the scroll content has 16pt padding on each side) so it
    /// can't widen the layout either.
    private var haloDiameter: CGFloat {
        let halo = effectiveDiameter * 1.4
        guard availableWidth > 0 else { return halo }
        return min(halo, max(effectiveDiameter, availableWidth - 32))
    }

    /// Greeting that matches the time of day rather than always "Good morning!".
    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: return String(localized: "Good morning!", comment: "Receiver home greeting, 5am-noon")
        case 12..<17: return String(localized: "Good afternoon!", comment: "Receiver home greeting, noon-5pm")
        case 17..<22: return String(localized: "Good evening!", comment: "Receiver home greeting, 5pm-10pm")
        default: return String(localized: "Hello!", comment: "Receiver home greeting, late night")
        }
    }

    var body: some View {
        ZStack {
            AmbientBackground(tone: viewModel.hasCheckedInToday ? .calm : .warm)

            ScrollView {
                VStack(spacing: 24) {
                    NotificationPermissionBanner()
                        .padding(.horizontal)

                    if viewModel.isOffline {
                        HStack(spacing: 8) {
                            Image(systemName: "wifi.slash")
                            // Plural variants live in Localizable.xcstrings
                            // (replaces the hand-rolled "check-in(s)").
                            Text(viewModel.pendingOfflineCount > 0
                                 ? String(localized: "Offline — \(viewModel.pendingOfflineCount) check-ins will sync when reconnected", comment: "Offline banner with queued check-in count (plural)")
                                 : String(localized: "You're offline", comment: "Offline banner, nothing queued"))
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DailyOKColor.warning)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassPill(style: .thin)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                        .accessibilityLabel(viewModel.pendingOfflineCount > 0
                            ? String(localized: "Offline. \(viewModel.pendingOfflineCount) check-ins pending sync.", comment: "VoiceOver: offline banner with queued check-in count (plural)")
                            : String(localized: "You are offline", comment: "VoiceOver: offline banner, nothing queued"))
                    }

                    if let solo {
                        SoloAlertBanner(viewModel: solo)
                            .padding(.horizontal)
                    }

                    Spacer().frame(height: 20)

                    // Streak + 7-day consistency header chips. Both chips
                    // self-hide when there isn't enough history (streak < 2,
                    // consistency < 50%), so first-day receivers see no header.
                    if !isSimpleMode && (viewModel.streakDays >= 2 || Streaks.badge(consistencyPercent: viewModel.consistencyPercent) != .none) {
                        HStack(spacing: 8) {
                            StreakChip(streakDays: viewModel.streakDays)
                            ConsistencyChip(badge: Streaks.badge(consistencyPercent: viewModel.consistencyPercent))
                        }
                    }

                    if viewModel.hasCheckedInToday {
                        statusCard.padding(.horizontal)
                    } else {
                        if viewModel.hasPendingRequest {
                            pendingRequestBanner.padding(.horizontal)
                        }
                        checkInButton
                            // Announce a snooze confirmation / error to VoiceOver
                            // when it appears (attached to a persistent view so
                            // the nil->text change is observed) — US-IOS105.
                            .announce(viewModel.snoozeConfirmation) { $0 }
                            .announce(viewModel.errorMessage) { $0 }
                        if viewModel.hasPendingRequest && viewModel.canSnooze {
                            snoozeButton.padding(.horizontal)
                        }
                        if let actionMessage = viewModel.actionMessage {
                            // A failed snooze: say so, but no "Try Again" — that
                            // button checks in, which is not what they asked.
                            Text(actionMessage)
                                .font(.subheadline)
                                .foregroundStyle(DailyOKColor.warning)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                        if let snoozeConfirmation = viewModel.snoozeConfirmation {
                            Text(snoozeConfirmation)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                                .transition(.opacity)
                        }
                    }

                    if let errorMessage = viewModel.errorMessage {
                        VStack(spacing: 12) {
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)

                            Button {
                                Task { await viewModel.performCheckIn() }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.clockwise")
                                    Text("Try Again")
                                }
                                .font(.subheadline.weight(.semibold))
                                .frame(minWidth: 120, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                        }
                        .padding(.horizontal)
                    }

                    if let solo {
                        SoloHomeCard(viewModel: solo) {
                            Task { await viewModel.loadStatus() }
                        }
                        .padding(.horizontal)
                    }

                    Spacer().frame(height: 20)
                }
                .padding()
                .readableContentWidth()
            }
            // Pinned below the scrolling content, so it is always on screen and
            // never sits beside the I'm OK button.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                needHelpBar
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                availableWidth = newWidth
            }

            moreMenu

            CelebrationOverlay(isVisible: $showCelebration) {
                showCelebration = false
            }
        }
        .sheet(isPresented: $showHealthSharing) {
            HealthSharingView()
        }
        .sheet(item: $watchOverSheet) { WatchOverSheetView(sheet: $0) }
        .task {
            await viewModel.loadStatus()
            // US-IOS017: refresh the opt-in passive "active today" signal (no-op
            // unless the receiver has turned activity sharing on).
            await HealthService.shared.reportTodayIfEnabled()
            // US-IOS036: offer Simple Mode once if the receiver is clearly using
            // accessibility settings (large text or VoiceOver) and hasn't already
            // enabled it. Helps seniors who set up their own device.
            if !simpleModeOffered, !viewModel.simpleMode,
               dynamicTypeSize.isAccessibilitySize || UIAccessibility.isVoiceOverRunning {
                simpleModeOffered = true
                showSimpleModeOffer = true
            }
            await askForReview()
        }
        .alert("Make check-in easier?", isPresented: $showSimpleModeOffer) {
            Button("Turn On Simple Mode") {
                Task { await viewModel.updateSimpleMode(true) }
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Simple Mode shows a larger, calmer screen with a bigger “I'm OK” button. You can change this anytime from the menu.")
        }
        // If a silent push request arrived while the app was backgrounded, or the
        // user checked in on another device, re-fetch on foreground so the home
        // screen reflects the true state instead of stale "please check in" UI.
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                // The sheet can be left open on "Sent" for hours.
                viewModel.clearSentRequest(olderThan: ReceiverViewModel.urgentSentDisplaySeconds)
                Task {
                    await viewModel.loadStatus()
                    await askForReview()
                }
            }
        }
        // When queued offline check-ins sync to the server, reload so the
        // "you're all set" card reflects the now-persisted check-in (or
        // vice-versa if the server rejected it).
        .onReceive(NotificationCenter.default.publisher(for: OfflineCheckInService.didSyncCheckIns)) { _ in
            Task { await viewModel.loadStatus() }
        }
        // Checked in from a notification while this screen was up: show
        // "all set" now instead of an "I'm OK" button for a done check-in.
        .onReceive(NotificationCenter.default.publisher(for: ReceiverCheckInAftermath.didCheckIn)) { _ in
            Task { await viewModel.loadStatus() }
        }
        // The next window, or the family asking, while this screen says "all set".
        .onReceive(NotificationCenter.default.publisher(for: ReceiverCheckInAftermath.didReceiveRequest)) { _ in
            Task { await viewModel.loadStatus() }
        }
        // A check-in tapped on the Apple Watch should immediately flip the phone
        // to "all set" rather than keep prompting (US-IOS082).
        .onReceive(NotificationCenter.default.publisher(for: PhoneWatchSync.didReceiveWatchCheckIn)) { _ in
            Task { await viewModel.loadStatus() }
        }
        .alert("Sign Out", isPresented: $showSignOutConfirmation) {
            Button("Sign Out", role: .destructive) {
                DailyOKHaptics.warning()
                Task { await authViewModel.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll stop receiving check-in notifications until you sign back in.")
        }
    }

    /// Asks for an App Store rating, only on 'For myself', and only when they come
    /// back to the app with today's check-in done. Never after the tap itself.
    private func askForReview() async {
        guard solo != nil, viewModel.isGoodReviewMoment(for: .forMyself) else { return }
        try? await Task.sleep(for: .seconds(ReviewPromptService.settleSeconds))
        guard !Task.isCancelled, isCalm, await viewModel.confirmReviewMoment(for: .forMyself), isCalm else { return }
        requestReview()
        ReviewPromptService.shared.markPrompted()
    }

    /// A warning that nobody would be alerted is not a moment to ask in.
    private var isCalm: Bool {
        guard case .friends? = solo?.alertState else { return false }
        return !authViewModel.biometricLocked && !showCelebration && ReviewPromptService.isScreenClear
    }

    /// Discreet menu — sign out + link into iOS notification settings.
    /// Placed top-right as an overlay so it stays accessible from either
    /// the check-in button state or the "all set" state without
    /// cluttering the main content.
    private var moreMenu: some View {
        VStack {
            HStack {
                Spacer()
                Menu {
                    // Receiver can self-serve their own display preferences
                    // here, instead of relying on a remote owner to toggle
                    // Simple Mode for them.
                    Section("Display") {
                        Toggle(isOn: Binding(
                            get: { viewModel.simpleMode },
                            set: { newValue in Task { await viewModel.updateSimpleMode(newValue) } }
                        )) {
                            Label("Simple Mode", systemImage: "textformat.size.larger")
                        }
                        Toggle(isOn: Binding(
                            get: { viewModel.audioConfirmationEnabled },
                            set: { newValue in Task { await viewModel.updateAudioConfirmation(newValue) } }
                        )) {
                            Label("Spoken Confirmation", systemImage: "speaker.wave.2.fill")
                        }
                    }
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Notification Settings", systemImage: "bell.badge")
                    }
                    Button {
                        showHealthSharing = true
                    } label: {
                        Label("Activity Sharing", systemImage: "figure.walk")
                    }
                    // Someone who checks in for themselves has these in Settings.
                    if solo == nil { WatchOverMenu(sheet: $watchOverSheet) }
                    Button(role: .destructive) {
                        showSignOutConfirmation = true
                    } label: {
                        Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    // For myself: they own the family, and Settings has it.
                    if solo == nil {
                        Button(role: .destructive) {
                            showDeleteAccount = true
                        } label: {
                            Label("Delete Account", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title2)
                        .foregroundStyle(DailyOKColor.green700)
                        .frame(width: 44, height: 44) // full-size tap target
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More options")
                .accessibilityAddTraits(.isButton)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .accountDeletion(.receiver, isPresented: $showDeleteAccount)
    }

    /// "I need help": the same in standard, Simple and Kid modes, before and
    /// after today's check-in. A red-outlined bar, unlike the green circle, and
    /// it only opens a confirmation.
    private var needHelpBar: some View {
        VStack(spacing: 8) {
            if let status = urgentStatusLine {
                Text(status)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            Button {
                DailyOKHaptics.light()
                // The sheet may have been closed before its result came in.
                viewModel.clearSentRequest()
                showUrgentHelp = true
            } label: {
                Label {
                    Text(String(localized: "I need help", comment: "Receiver home: opens the urgent request sheet"))
                        .foregroundStyle(Color.primary)
                } icon: {
                    Image(systemName: "exclamationmark.bubble.fill")
                        .foregroundStyle(.red)
                }
                .font(isSimpleMode ? Font.title2.weight(.semibold) : Font.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(.systemBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.red, lineWidth: 2)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "I need help", comment: "VoiceOver: opens the urgent request sheet"))
            .accessibilityHint(solo == nil
                ? String(localized: "Opens a screen where you can ask your family for help or a call", comment: "VoiceOver hint for the I need help button")
                : String(localized: "Opens a screen where you can ask your friends for help or a call", comment: "VoiceOver hint for the I need help button, For myself"))
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 8)
        .readableContentWidth()
        .background(.bar)
        .sheet(isPresented: $showUrgentHelp, onDismiss: {
            // A result that was seen is done with. One that failed stays on the
            // home screen until it is retried or answered with I'm OK.
            viewModel.clearSentRequest()
        }) {
            UrgentHelpView(viewModel: viewModel)
        }
        .announce(viewModel.urgentState) { $0.announcement }
    }

    private var urgentStatusLine: String? {
        if case .notSent = viewModel.urgentState {
            return String(localized: "Your last request may not have reached anyone. Tap below to try again or call.", comment: "Receiver home: an urgent request was not sent or not confirmed")
        }
        return viewModel.urgentState.title
    }

    private var pendingRequestBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge.fill")
                .font(.title3)
                .foregroundStyle(DailyOKColor.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(pendingTitle)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text(solo == nil ? "Tap \"I'm OK\" below to let them know you're alright." : "Tap \"I'm OK\" below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .glassPill(style: .thin)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(solo == nil
            ? String(localized: "Your family is waiting for you to check in.")
            : pendingTitle)
    }

    private var pendingTitle: String {
        if solo != nil {
            return String(localized: "It's time to check in", comment: "For myself home: a check-in is due")
        }
        return isKidMode
            ? String(localized: "Your family wants to hear from you!")
            : String(localized: "Your family is waiting")
    }

    /// Lets a receiver who can't act right now defer escalation by 15 minutes
    /// instead of triggering a false alarm to their family.
    private var snoozeButton: some View {
        Button {
            Task { await viewModel.snoozePendingRequest() }
        } label: {
            HStack(spacing: 8) {
                if viewModel.isSnoozing {
                    ProgressView()
                } else {
                    Image(systemName: "clock.arrow.circlepath")
                }
                Text("Remind me in \(ReceiverViewModel.snoozeMinutes) min")
                    .fontWeight(.medium)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        }
        .buttonStyle(.bordered)
        .tint(.secondary)
        .disabled(viewModel.isSnoozing)
        .accessibilityLabel(solo == nil
            ? String(localized: "Remind me in \(ReceiverViewModel.snoozeMinutes) minutes. Defers the alert to your family.")
            : String(localized: "Remind me in \(ReceiverViewModel.snoozeMinutes) minutes. Any alert to your friends waits too."))
    }

    private var checkInButton: some View {
        VStack(spacing: 24) {
            Text(greeting)
                .font(.title2)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                // The button below already announces the action; hide the
                // decorative greeting so VoiceOver presents one clear control.
                .accessibilityHidden(true)

            Button {
                DailyOKHaptics.medium()
                Task {
                    await viewModel.performCheckIn()
                    if viewModel.hasCheckedInToday {
                        DailyOKHaptics.success()
                        animateCheckmark()
                        if viewModel.lastResponseWasUrgent {
                            // The server answered with today's request for help,
                            // so "your family has been notified" may be false.
                        } else if !viewModel.checkInSavedOffline {
                            // Simple Mode keeps the screen calm — skip confetti.
                            if !isSimpleMode { showCelebration = true }
                            // Spoken/audible confirmation for low-vision receivers
                            // (only on a confirmed online check-in).
                            if viewModel.audioConfirmationEnabled {
                                if solo == nil { CheckInAudio.confirm() } else { CheckInAudio.confirm(statusAccessibilityLabel) }
                            }
                            // No App Store rating prompt here. This screen exists
                            // to be one tap and done; a system dialog two seconds
                            // after "I'm OK" is the opposite. Owners, who use the
                            // app more deeply, are the ones to ask.
                        } else {
                            // Offline-queued: still give low-vision receivers a
                            // distinct spoken cue so a saved-but-not-yet-sent
                            // check-in isn't indistinguishable from silence.
                            if viewModel.audioConfirmationEnabled {
                                CheckInAudio.confirm("Saved. Your check-in will be sent when you're back online.")
                            }
                        }
                    } else if viewModel.errorMessage != nil {
                        DailyOKHaptics.error()
                    }
                }
            } label: {
                ZStack {
                    // Aurora halo — two soft orbs behind the button for premium
                    // depth. Hidden in Simple Mode to keep the screen calm and
                    // high-contrast for senior receivers.
                    if !isSimpleMode {
                        Circle()
                            .fill(DailyOKColor.green300.opacity(0.5))
                            .frame(width: haloDiameter, height: haloDiameter)
                            .blur(radius: 40)
                            .scaleEffect(isPulsing ? 1.05 : 1.0)
                        Circle()
                            .fill(DailyOKColor.teal.opacity(0.4))
                            .frame(width: min(effectiveDiameter * 1.2, haloDiameter), height: min(effectiveDiameter * 1.2, haloDiameter))
                            .blur(radius: 30)
                            .offset(x: 20, y: 20)
                            .scaleEffect(isPulsing ? 1.08 : 1.0)
                    }

                    // Main button — brand gradient with a glass highlight on top
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: isKidMode
                                    ? [DailyOKColor.green400, DailyOKColor.teal]
                                    : [DailyOKColor.green400, DailyOKColor.green600],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: effectiveDiameter, height: effectiveDiameter)
                        .overlay(
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.35), Color.white.opacity(0.0)],
                                        startPoint: .top,
                                        endPoint: .center
                                    )
                                )
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                        )
                        .shadow(color: DailyOKColor.green600.opacity(0.45), radius: isPulsing ? 28 : 18, y: 8)
                        .scaleEffect(buttonScale)

                    if showCheckmark {
                        Image(systemName: "checkmark")
                            .font(.system(size: 60, weight: .bold))
                            .foregroundStyle(.white)
                            .scaleEffect(checkmarkScale)
                            .opacity(checkmarkOpacity)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "hand.tap.fill")
                                .font(.system(size: tapIconSize))
                                .foregroundStyle(.white)

                            Text(isKidMode ? "I'm OK! 👋" : "I'm OK")
                                .font(.system(size: tapTextSize, weight: .bold))
                                .foregroundStyle(.white)
                                // Keep the label inside the circle at the largest
                                // Dynamic Type sizes instead of overflowing it.
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        }
                        // Propose the circle's inner width so the label (and its
                        // minimumScaleFactor) fits the capped circle, not the screen.
                        .frame(maxWidth: effectiveDiameter * 0.78)
                    }
                }
            }
            .buttonStyle(.pressable)
            .disabled(viewModel.isCheckingIn)
            .accessibilityLabel(solo == nil
                ? String(localized: "Tap to check in and let your family know you're okay")
                : String(localized: "Tap to check in for today", comment: "VoiceOver: the check-in button, For myself"))
            .accessibilityAddTraits(.isButton)
            .onAppear {
                // No pulsing in Simple Mode — a steady, calm target is easier
                // for senior receivers to focus on and tap.
                guard !reduceMotion, !isSimpleMode else { return }
                withAnimation(.easeInOut(duration: 2).repeatForever(autoreverses: true)) {
                    isPulsing = true
                    buttonScale = 1.05
                }
            }
            .onDisappear {
                // Reset to base so a later re-insertion of this button (e.g. after
                // Undo re-shows it) actually animates again. Without this,
                // isPulsing/buttonScale stay at their end-state values and the
                // next onAppear animates to the already-current values — a no-op —
                // leaving the button static.
                isPulsing = false
                buttonScale = 1.0
            }

            if viewModel.isCheckingIn {
                ProgressView("Checking in...")
                    .font(.body)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }

            Text(solo == nil ? "Tap to let your family know you're OK" : "Tap to check in for today")
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                // Redundant with the button's accessibility label.
                .accessibilityHidden(true)
        }
    }

    private var statusTitle: String {
        if viewModel.lastResponseWasUrgent {
            return viewModel.lastCheckIn?.responseType == .callMe
                ? String(localized: "You asked for a call", comment: "Receiver home: today's latest response was Call me")
                : String(localized: "You asked for help", comment: "Receiver home: today's latest response was I need help")
        }
        return isKidMode
            ? String(localized: "Awesome! Your parents know you're OK! 🎉")
            : String(localized: "You're all set!")
    }

    private var statusFootnote: String {
        if viewModel.lastResponseWasUrgent {
            return String(localized: "If nobody has been in touch, call them or tap I need help again.", comment: "Receiver home: shown after an urgent request, which may not have reached anyone")
        }
        return viewModel.checkInSavedOffline
            ? String(localized: "Saved on this phone. It will be sent as soon as you're back online.")
            : solo == nil
                ? String(localized: "Your family has been notified")
                : String(localized: "Your check-in for today is recorded.", comment: "For myself home: nobody is told about an I'm OK")
    }

    private var statusAccessibilityLabel: String {
        if viewModel.lastResponseWasUrgent { return statusTitle }
        return viewModel.checkInSavedOffline
            ? String(localized: "Check-in saved. It will be sent when you're back online.")
            : solo == nil
                ? String(localized: "Checked in successfully. Your family has been notified.")
                : String(localized: "You're all set. Your check-in for today is recorded.", comment: "VoiceOver and spoken confirmation, For myself")
    }

    private var statusCard: some View {
        VStack(spacing: 16) {
            Image(systemName: viewModel.lastResponseWasUrgent ? "exclamationmark.bubble.fill" : "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(viewModel.lastResponseWasUrgent ? Color.red : Color.green)
                .symbolEffect(.bounce, value: reduceMotion ? false : viewModel.hasCheckedInToday)
                .accessibilityHidden(true)

            Text(statusTitle)
                .font(.title2)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)

            if let checkIn = viewModel.lastCheckIn {
                Text(viewModel.lastResponseWasUrgent
                     ? String(localized: "Asked at \(checkIn.checkedInAt.formatted(date: .omitted, time: .shortened))", comment: "Time of today's request for help or a call")
                     : String(localized: "Checked in at \(checkIn.checkedInAt.formatted(date: .omitted, time: .shortened))"))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }

            if let nextTime = viewModel.nextCheckInTime {
                Text("Next check-in: \(Self.nextCheckInLabel(nextTime))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }

            Text(statusFootnote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)

            if let actionMessage = viewModel.actionMessage {
                Text(actionMessage)
                    .font(.footnote)
                    .foregroundStyle(DailyOKColor.warning)
                    .multilineTextAlignment(.center)
            }

            // Undo grace window for an accidental tap (US-IOS048). Visible only
            // while the server-side window is open; clears itself when it lapses.
            if viewModel.canUndo {
                Button {
                    DailyOKHaptics.light()
                    Task { await viewModel.undoCheckIn() }
                } label: {
                    HStack(spacing: 6) {
                        if viewModel.isUndoing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        Text(isKidMode ? "Oops, undo" : "Undo")
                    }
                    .font(.subheadline.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
                .disabled(viewModel.isUndoing)
                .padding(.top, 4)
                .accessibilityHint("Reverses your check-in if you tapped by mistake")
            }

            if let mood = viewModel.selectedMood {
                HStack(spacing: 6) {
                    // Simple Mode is an emoji-free, text-only presentation.
                    if !isSimpleMode {
                        Text(mood.emoji)
                    }
                    Text(mood.feelingSentence)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(mood.feelingSentence)
            } else if viewModel.shouldPromptForMood && !isSimpleMode {
                moodPicker.padding(.top, 8)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassCard(style: .regular, radius: DailyOKGlass.radiusLarge, elevation: DailyOKElevation.level3)
        .overlay(
            RoundedRectangle(cornerRadius: DailyOKGlass.radiusLarge, style: .continuous)
                .strokeBorder(DailyOKColor.green300.opacity(0.4), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(statusAccessibilityLabel)
    }

    private var moodPicker: some View {
        VStack(spacing: 10) {
            Text(isKidMode ? "How are you feeling?" : "How are you feeling? (optional)")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            let moods = isKidMode ? Mood.kidMoods : Mood.standardMoods
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 12)], spacing: 12) {
                ForEach(moods, id: \.self) { mood in
                    Button {
                        DailyOKHaptics.light()
                        Task { await viewModel.setMood(mood) }
                    } label: {
                        VStack(spacing: 4) {
                            Text(mood.emoji)
                                .font(.title2)
                            Text(mood.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .minimumScaleFactor(0.8)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44) // 44pt min + wrap/scale at large sizes (US-IOS105)
                        .padding(.vertical, 8)
                        .glassPill(style: .thin)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(mood.feelingSentence)
                }
            }
        }
    }

    /// "Today at 6:00 PM", "Tomorrow at 8:00 AM" or "Monday at 8:00 AM". It
    /// said "Tomorrow" whatever the date — wrong for a second window later
    /// today, or after a weekend with no check-ins.
    static func nextCheckInLabel(_ date: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) {
            return String(localized: "Today at \(time)")
        }
        if calendar.isDateInTomorrow(date) {
            return String(localized: "Tomorrow at \(time)")
        }
        let day = date.formatted(.dateTime.weekday(.wide))
        return String(localized: "\(day) at \(time)")
    }

    private func animateCheckmark() {
        showCheckmark = true
        if reduceMotion {
            checkmarkScale = 1.0
            checkmarkOpacity = 1.0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                showCheckmark = false
            }
        } else {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.5)) {
                checkmarkScale = 1.2
                checkmarkOpacity = 1.0
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.2)) {
                checkmarkScale = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                showCheckmark = false
            }
        }
    }
}
