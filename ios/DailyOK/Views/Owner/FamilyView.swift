import SwiftUI
import CoreImage.CIFilterBuiltins

struct FamilyView: View {
    @EnvironmentObject var appState: AppState
    @State private var family: Family?
    @State private var members: [FamilyMember] = []
    @State private var showInviteSheet = false
    @State private var isLoading = false
    @State private var showTransferAlert = false
    @State private var transferTarget: FamilyMember?
    @State private var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @State private var memberToRemove: FamilyMember?
    @State private var showRemoveConfirmation = false
    @State private var showPaywall = false
    /// Member whose invite is currently being re-sent (drives row spinner / disable).
    @State private var resendingMemberId: UUID?
    /// Transient success toast after a re-send.
    @State private var resendToast: String?
    /// Invite record re-created for a resend; drives the native Messages composer.
    @State private var pendingResendInvite: InviteDetails?
    /// Display name of the member being re-invited, for the post-send toast.
    @State private var resendTargetName: String?
    /// Invites sent but not yet used ("Waiting to join").
    @State private var pendingInvites: [PendingInvite] = []
    @State private var inviteToCancel: PendingInvite?

    /// Receivers currently occupying a slot (active or pending invite). Excludes
    /// deactivated receivers so a removed member doesn't silently push the owner
    /// to the paywall.
    private var currentReceiverCount: Int {
        members.filter { $0.role == .receiver && $0.status != .deactivated }.count
    }

    private var receiverLimitReached: Bool {
        currentReceiverCount >= (family?.maxReceivers ?? 1)
    }
    @Namespace private var heroNamespace

    private var isOwner: Bool { appState.currentUserRole == .owner }

    var body: some View {
        NavigationStack {
            List {
                if let family {
                    Section("Family") {
                        HStack {
                            Text(family.name)
                                .font(.headline)
                            Spacer()
                            Text(family.subscriptionTier.displayName)
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.2))
                                .cornerRadius(8)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button {
                                Task { await loadData() }
                            } label: {
                                Text("Try Again")
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 4)
                    }
                } else if isLoading && members.isEmpty {
                    Section {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    }
                }

                Section("Members") {
                    ForEach(members) { member in
                        NavigationLink {
                            if member.role == .receiver && isOwner {
                                ReceiverSettingsView(member: member)
                                    .modifier(HeroSourceModifier(id: member.id, namespace: heroNamespace, isDetail: true))
                            }
                        } label: {
                            MemberRow(member: member)
                                .modifier(HeroSourceModifier(id: member.id, namespace: heroNamespace, isDetail: false))
                        }
                        .simultaneousGesture(TapGesture().onEnded {
                            if member.role == .receiver && isOwner {
                                DailyOKHaptics.selection()
                            }
                        })
                        .disabled(!(member.role == .receiver && isOwner))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if isOwner && member.role != .owner {
                                Button("Remove", role: .destructive) {
                                    memberToRemove = member
                                    showRemoveConfirmation = true
                                }
                            }
                        }
                        .swipeActions(edge: .leading) {
                            if isOwner && member.status == .invited {
                                Button("Re-send") {
                                    Task { await resendInvite(member) }
                                }
                                .tint(.blue)
                                .disabled(resendingMemberId != nil)
                            }
                            // Surface Transfer Ownership as a visible swipe action
                            // (standard, discoverable gesture) — not only buried in
                            // the long-press context menu.
                            if isOwner && member.role != .owner && member.status == .active {
                                Button {
                                    transferTarget = member
                                    showTransferAlert = true
                                } label: {
                                    Label("Transfer", systemImage: "arrow.right.arrow.left")
                                }
                                .tint(.orange)
                            }
                        }
                        .contextMenu {
                            if isOwner && member.role != .owner && member.status == .active {
                                Button {
                                    transferTarget = member
                                    showTransferAlert = true
                                } label: {
                                    Label("Transfer Ownership", systemImage: "arrow.right.arrow.left")
                                }
                            }
                            if isOwner && member.status == .invited {
                                Button {
                                    Task { await resendInvite(member) }
                                } label: {
                                    Label("Re-send Invite", systemImage: "arrow.clockwise")
                                }
                                .disabled(resendingMemberId != nil)
                            }
                        }
                    }
                }

                if isOwner && !pendingInvites.isEmpty {
                    Section {
                        ForEach(pendingInvites) { invite in
                            PendingInviteRow(invite: invite)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Cancel Invite", role: .destructive) {
                                        inviteToCancel = invite
                                    }
                                }
                                .swipeActions(edge: .leading) {
                                    Button("Re-send") {
                                        Task { await resendPendingInvite(invite) }
                                    }
                                    .tint(.blue)
                                    .disabled(resendingMemberId != nil)
                                }
                                .contextMenu {
                                    Button {
                                        Task { await resendPendingInvite(invite) }
                                    } label: {
                                        Label("Re-send Invite", systemImage: "arrow.clockwise")
                                    }
                                    .disabled(resendingMemberId != nil)
                                    Button(role: .destructive) {
                                        inviteToCancel = invite
                                    } label: {
                                        Label("Cancel Invite", systemImage: "xmark.circle")
                                    }
                                }
                        }
                    } header: {
                        Text("Waiting to Join")
                    } footer: {
                        Text("Swipe right to re-send, left to cancel. A re-sent invite replaces the old link and code.")
                    }
                }

                if isOwner {
                    FamilyViewersLinkSection(familyId: family?.id)

                    Section {
                        Button {
                            // Gate on the family's receiver limit client-side and
                            // present the paywall instead of letting the invite
                            // request fail server-side with a raw error.
                            if receiverLimitReached {
                                showPaywall = true
                            } else {
                                showInviteSheet = true
                            }
                        } label: {
                            Label("Invite Family Member", systemImage: "person.badge.plus")
                        }
                    } footer: {
                        if let family {
                            Text("\(currentReceiverCount) of \(family.maxReceivers) receiver\(family.maxReceivers == 1 ? "" : "s") used.")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AmbientBackground(tone: .neutral))
            .navigationTitle("Family")
            .overlay(alignment: .bottom) {
                if let resendToast {
                    Label(resendToast, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(DailyOKColor.green600))
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .accessibilityHidden(true) // announced via UIAccessibility.post
                }
            }
            .refreshable { await loadData() }
            .task { await loadData() }
            .sheet(isPresented: $showInviteSheet) {
                InviteReceiverSheet { await loadData() }
                    .dailyokGlassSheet(style: .regular)
            }
            .inviteComposer(item: $pendingResendInvite) { sent in
                handleResendComposerFinish(sent: sent)
            }
            .sheet(isPresented: $showPaywall) {
                // Wrap in a NavigationStack so the paywall has a title bar and an
                // explicit Done button (App Review expects a dismissible paywall).
                NavigationStack {
                    SubscriptionView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showPaywall = false }
                            }
                        }
                }
            }
            .alert("Transfer Ownership", isPresented: $showTransferAlert) {
                Button("Transfer", role: .destructive) {
                    DailyOKHaptics.warning()
                    if let target = transferTarget {
                        Task { await transferOwnership(to: target) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Are you sure you want to transfer ownership to \(transferTarget?.user?.displayName ?? "this member")? You will become a Viewer and lose control of settings and billing.")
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
                    Task { await cancelInvite(invite) }
                }
                Button("Keep", role: .cancel) {}
            } message: { invite in
                Text("The link and setup code sent to \(invite.name ?? "this person") will stop working.")
            }
            .alert("Remove Member", isPresented: $showRemoveConfirmation) {
                Button("Remove", role: .destructive) {
                    DailyOKHaptics.warning()
                    if let member = memberToRemove {
                        Task { await removeMember(member) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Are you sure you want to remove \(memberToRemove?.user?.displayName ?? "this member") from your family? They will no longer receive check-in requests.")
            }
        }
    }

    private func loadData() async {
        isLoading = true
        errorMessage = nil
        do {
            let fam = try await FamilyService.shared.getFamily()
            family = fam
            if let fam {
                members = try await FamilyService.shared.getFamilyMembers(familyId: fam.id)
                if isOwner {
                    // Non-fatal: the member list is what matters if this fails.
                    pendingInvites = (try? await FamilyService.shared.pendingInvites(familyId: fam.id)) ?? pendingInvites
                }
            }
        } catch {
            // Surface the failure instead of silently showing an empty list.
            errorMessage = DailyOKError.network(error).localizedDescription
        }
        isLoading = false
    }

    private func removeMember(_ member: FamilyMember) async {
        guard member.role != .owner else { return }

        // The failure used to be discarded with `try?` (US-IOS146). The reload
        // below then put the still-active member back in the list with no
        // explanation, which reads as a UI glitch rather than "this did not
        // work" — and removing someone is how an owner revokes a viewer's access
        // to a relative's location and care notes. Failing that quietly is the
        // wrong way to fail.
        //
        // resendInvite, immediately below, already reports its errors; this was
        // the one mutation in the file that did not.
        var failure: Error?
        do {
            if member.role == .viewer {
                // Also closes an open invite that would let them straight back in.
                try await FamilyService.shared.removeViewer(familyId: member.familyId, userId: member.userId)
            } else {
                try await FamilyService.shared.removeMember(memberId: member.id)
            }
        } catch {
            failure = error
        }

        // Reload either way, so the list matches the server whichever happened.
        await loadData()

        // Reported AFTER the reload on purpose: loadData() clears errorMessage
        // on entry, so setting it before would wipe the message we just wrote.
        if let failure {
            errorMessage = edgeErrorMessage(failure, fallback: DailyOKError.network(failure).localizedDescription)
        }
    }

    private func resendInvite(_ member: FamilyMember) async {
        guard let family, member.status == .invited, resendingMemberId == nil else { return }
        resendingMemberId = member.id
        errorMessage = nil
        defer { resendingMemberId = nil }

        // Preserve the receiver's actual configured check-in time instead of
        // silently resetting it to a hardcoded 08:00 on every re-send.
        let checkinTime = await currentCheckinTime(for: member)
        do {
            // Re-create the invite record, then present the native composer so
            // the owner re-sends the text from their own number.
            let invite = try await FamilyService.shared.inviteReceiver(
                familyId: family.id,
                name: member.user?.displayName ?? "Family Member",
                phone: member.user?.phone ?? "",
                checkinTime: checkinTime
            )
            resendTargetName = member.user?.displayName ?? "them"
            pendingResendInvite = invite
        } catch {
            DailyOKHaptics.error()
            errorMessage = DailyOKError.network(error).localizedDescription
        }
    }

    /// Re-send an invite that hasn't been used: the server creates a fresh link
    /// and code and expires the old ones, then the owner sends the new text.
    private func resendPendingInvite(_ invite: PendingInvite) async {
        guard let family, let phone = invite.phone, resendingMemberId == nil else { return }
        resendingMemberId = invite.id
        errorMessage = nil
        defer { resendingMemberId = nil }
        do {
            let details = try await FamilyService.shared.inviteReceiver(
                familyId: family.id,
                name: invite.name ?? "Family Member",
                phone: phone,
                checkinTime: String((invite.checkinTime ?? "08:00").prefix(5))
            )
            resendTargetName = invite.name ?? "them"
            pendingResendInvite = details
            await loadData()
        } catch {
            DailyOKHaptics.error()
            errorMessage = edgeErrorMessage(error, fallback: DailyOKError.network(error).localizedDescription)
        }
    }

    private func cancelInvite(_ invite: PendingInvite) async {
        var failure: Error?
        do {
            try await FamilyService.shared.cancelInvite(id: invite.id)
            DailyOKHaptics.success()
        } catch {
            failure = error
        }
        await loadData()
        // After the reload, which clears errorMessage on entry.
        if let failure {
            errorMessage = DailyOKError.network(failure).localizedDescription
        }
    }

    /// Called when the resend composer closes. Surface the success toast only on
    /// a real send.
    private func handleResendComposerFinish(sent: Bool) {
        let name = resendTargetName ?? "them"
        resendTargetName = nil
        guard sent else { return }
        DailyOKHaptics.success()
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Invite re-sent to \(name)"))
        withAnimation { resendToast = "Invite re-sent to \(name)" }
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation { resendToast = nil }
        }
    }

    /// The receiver's current check-in time as "HH:mm", read from their
    /// receiver_settings row. Falls back to "08:00" only if it can't be read.
    private func currentCheckinTime(for member: FamilyMember) async -> String {
        struct Row: Decodable { let checkin_time: String? }
        do {
            let row: Row = try await SupabaseService.shared.client
                .from("receiver_settings")
                .select("checkin_time")
                .eq("family_member_id", value: member.id.uuidString)
                .single()
                .execute()
                .value
            if let t = row.checkin_time, t.count >= 5 {
                return String(t.prefix(5)) // "HH:mm:ss" -> "HH:mm"
            }
        } catch {
            // Fall through to default.
        }
        return "08:00"
    }

    private func transferOwnership(to member: FamilyMember) async {
        guard let family else { return }
        do {
            // Single transactional RPC: families.owner_id + both role updates
            // succeed or fail as a unit, and the server enforces that only the
            // current owner can transfer (see migration 00045).
            try await SupabaseService.shared.client
                .rpc("transfer_family_ownership",
                     params: [
                        "p_family_id": family.id.uuidString,
                        "p_new_owner_user_id": member.userId.uuidString,
                     ])
                .execute()

            // Reflect the demotion immediately so ContentView swaps OwnerTabView
            // for ViewerTabView instead of leaving stale owner-only controls up.
            appState.currentUserRole = .viewer
            await loadData()
        } catch {
            errorMessage = DailyOKError.network(error).localizedDescription
        }
    }
}

/// Attaches a matchedTransitionSource on iOS 18+ and a standard zoom navigation
/// transition on the destination. Falls back to no-op on older iOS.
private struct HeroSourceModifier: ViewModifier {
    let id: UUID
    let namespace: Namespace.ID
    let isDetail: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            if isDetail {
                content.navigationTransition(.zoom(sourceID: id, in: namespace))
            } else {
                content.matchedTransitionSource(id: id, in: namespace)
            }
        } else {
            content
        }
    }
}

struct MemberRow: View {
    let member: FamilyMember

    var body: some View {
        HStack {
            ZStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)

                Image(systemName: statusIcon)
                    .font(.system(size: 6, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(member.user?.displayName ?? "Invited")
                    .font(.body)

                HStack(spacing: 4) {
                    Text(member.role.rawValue.capitalized)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if member.role == .receiver {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.quaternary)
                    }
                }
            }

            Spacer()

            if member.status == .invited {
                Label("Invited", systemImage: "envelope")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: statusIcon)
                        .font(.caption2)
                    Text(member.status.rawValue.capitalized)
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(statusColor.opacity(0.15))
                .cornerRadius(8)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(member.user?.displayName ?? "Invited"), \(member.role.rawValue), status: \(statusLabel)")
    }

    private var statusColor: Color {
        switch member.status {
        case .active: return .green
        case .invited: return .orange
        case .deactivated: return .gray
        }
    }

    private var statusIcon: String {
        switch member.status {
        case .active: return "checkmark"
        case .invited: return "clock"
        case .deactivated: return "xmark"
        }
    }

    private var statusLabel: String {
        switch member.status {
        case .active: return "Active"
        case .invited: return "Invited"
        case .deactivated: return "Deactivated"
        }
    }
}

/// A sent invite nobody has used yet.
private struct PendingInviteRow: View {
    let invite: PendingInvite

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "envelope.badge")
                .foregroundStyle(.orange)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(invite.name ?? "Invited")
                    .font(.body)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let code = invite.pairingCode {
                Text(code)
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Setup code \(code.map(String.init).joined(separator: " "))")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        let days = Calendar.current.dateComponents([.day], from: Date(), to: invite.expiresAt).day ?? 0
        let expiry = days >= 1
            ? String(localized: "expires in \(days) day\(days == 1 ? "" : "s")")
            : String(localized: "expires today")
        if let phone = invite.phone, !phone.isEmpty {
            return "\(phone) · \(expiry)"
        }
        return expiry
    }
}

// MARK: - Invite Sheet with Setup Guide

struct InviteReceiverSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var phone = ""
    @State private var checkinTime = Date()
    @State private var isLoading = false
    @State private var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    @State private var inviteSent = false
    @State private var showSetupGuide = false
    /// Drives the native Messages composer once the invite record exists.
    @State private var pendingInvite: InviteDetails?
    /// The invite that was sent, kept for the code / QR / share shown after.
    @State private var sentInvite: InviteDetails?
    @FocusState private var focusedField: Field?

    private enum Field { case name, phone }

    /// Mirror OnboardingViewModel.canInviteReceiver: require a non-empty trimmed
    /// name and a plausible (>=10-digit) phone so we don't fire an SMS to garbage
    /// like "abc"/"5" (US-IOS104).
    private var canSendInvite: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && phone.filter(\.isNumber).count >= 10
            && !isLoading
    }

    let onComplete: () async -> Void

    var body: some View {
        NavigationStack {
            Form {
                if !inviteSent {
                    // How It Works
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("How It Works", systemImage: "info.circle.fill")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundStyle(.green)

                            InstructionRow(number: 1, text: "Enter their name and phone number below")
                            InstructionRow(number: 2, text: "Your Messages app opens with a ready-to-send text — you tap send")
                            InstructionRow(number: 3, text: "They tap the link, get the app, and sign in with that same phone number")
                            InstructionRow(number: 4, text: "They're connected automatically. On an iPad or another number, they enter the setup code from the text instead")
                        }
                        .padding(.vertical, 4)
                    }

                    Section {
                        TextField("Name", text: $name)
                            .textContentType(.name)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .name)
                            .onSubmit { focusedField = .phone }

                        TextField("Phone Number", text: $phone)
                            .textContentType(.telephoneNumber)
                            .keyboardType(.phonePad)
                            .focused($focusedField, equals: .phone)
                    } header: {
                        Text("Receiver Details")
                    } footer: {
                        Text("Use the phone number they'll sign into the app with. This is how they're automatically matched to your family.")
                    }

                    Section {
                        DatePicker("Daily Check-In Time", selection: $checkinTime, displayedComponents: .hourAndMinute)
                    } header: {
                        Text("Check-In Schedule")
                    } footer: {
                        Text("You can customize the schedule later (weekday/weekend, per-day, pause, etc.) from their settings.")
                    }

                    Section {
                        Text("Tapping Send Invite opens your Messages app with a prewritten text to this person — it's sent from your own phone number, and you choose whether to send it. Standard message rates may apply. See our Privacy Policy (dailyok.net/privacy) and Terms of Use (dailyok.net/terms).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let error = errorMessage {
                        Section {
                            Text(error)
                                .foregroundStyle(.red)
                                .font(.caption)
                        }
                    }
                } else {
                    // Success state with setup guide preview
                    Section {
                        VStack(spacing: 16) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 48))
                                .foregroundStyle(.green)

                            Text("Invite Sent to \(name)!")
                                .font(.headline)

                            Text("Your text to \(phone) is on its way with instructions to download and set up the app.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }

                    if let sentInvite {
                        InviteHandoffSection(invite: sentInvite)
                    }

                    Section {
                        Button {
                            showSetupGuide = true
                        } label: {
                            HStack {
                                Image(systemName: "list.number")
                                Text("View Setup Guide for \(name)")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } footer: {
                        Text("Share these instructions with \(name) if they need help getting set up.")
                    }

                    Section("What's Next") {
                        VStack(alignment: .leading, spacing: 8) {
                            NextStepRow(icon: "clock", text: "Once they sign in, they'll appear in your Family tab")
                            NextStepRow(icon: "gearshape", text: "Tap their name to customize schedule, escalation, and more")
                            NextStepRow(icon: "bell.badge", text: "You can send a manual check-in anytime from their settings")
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AmbientBackground(tone: .calm))
            .navigationTitle(inviteSent ? "Invite Sent" : "Invite Receiver")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if !inviteSent {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send Invite") {
                            Task { await sendInvite() }
                        }
                        .disabled(!canSendInvite)
                    }
                }
            }
            .sheet(isPresented: $showSetupGuide) {
                ReceiverSetupGuideView(receiverName: name)
                    .dailyokGlassSheet(style: .thick)
            }
            .inviteComposer(item: $pendingInvite) { sent in
                if sent {
                    errorMessage = nil
                    inviteSent = true
                } else {
                    errorMessage = String(localized: "Message not sent. Tap Send Invite to try again.")
                }
            }
        }
    }

    private func sendInvite() async {
        guard let family = try? await FamilyService.shared.getFamily() else {
            errorMessage = String(localized: "Family not found")
            return
        }

        isLoading = true
        errorMessage = nil
        // Wire format for the backend — POSIX-locked to keep the 24h "HH:mm"
        // contract stable across user locales (US-IOS044).
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"

        do {
            // Create the invite record, then present the native composer so the
            // owner sends the text from their own number. The success state is
            // shown only after the composer reports a real send.
            let invite = try await FamilyService.shared.inviteReceiver(
                familyId: family.id,
                name: name,
                phone: phone,
                checkinTime: formatter.string(from: checkinTime)
            )
            await onComplete()
            sentInvite = invite
            pendingInvite = invite
        } catch {
            errorMessage = edgeErrorMessage(error, fallback: error.localizedDescription)
        }
        isLoading = false
    }
}

/// After an invite is sent: the setup code, a QR code of the link (for when
/// the owner is with them in person), and a way to send it by other means.
private struct InviteHandoffSection: View {
    let invite: InviteDetails

    var body: some View {
        Section {
            if let code = invite.pairingCode {
                HStack {
                    Text("Setup code")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(code)
                        .font(.title3.monospacedDigit().weight(.bold))
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Setup code \(code.map(String.init).joined(separator: " "))")
            }

            if let link = invite.inviteLink, let qr = QRCode.image(for: link) {
                VStack(spacing: 8) {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 200, maxHeight: 200)
                        .accessibilityLabel("QR code for the invite link")
                    Text("With them now? They can scan this with their phone's camera.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            ShareLink(item: invite.message) {
                Label("Send the invite another way", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("Other ways to connect")
        }
    }
}

enum QRCode {
    /// A crisp QR code for `string`, or nil if it can't be generated.
    static func image(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Helper Views

private struct InstructionRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number).")
                .font(.caption)
                .fontWeight(.bold)
                .foregroundStyle(.green)
                .frame(width: 16, alignment: .trailing)

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct NextStepRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.green)
                .frame(width: 20)

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
