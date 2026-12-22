import SwiftUI
import os
import AuthenticationServices
import StoreKit

struct SettingsView: View {
    @EnvironmentObject var authViewModel: AuthViewModel
    @EnvironmentObject var appState: AppState
    // A shared singleton: observe it, don't let this view claim ownership.
    @ObservedObject private var subscriptionService = SubscriptionService.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showDeleteConfirmation = false
    @State private var deleteConfirmText = ""
    @State private var showSignOutConfirmation = false
    @State private var showManageSubscriptions = false
    @State private var isExportingData = false
    @State private var exportedData: String?
    @State private var showExportSheet = false
    @State private var isRestoring = false
    @State private var restoreOutcome: RestoreOutcome?
    @State private var isDeleting = false
    @AppStorage(EscalationActivityManager.toggleKey) private var liveActivitiesEnabled = true

    private var isOwner: Bool { appState.currentUserRole == .owner }
    /// They check in themselves, so the settings about watching someone don't apply.
    private var isSolo: Bool { isOwner && appState.familyMode == .solo }

    /// Set when shown as a sheet, which needs its own way out.
    private let onDone: (() -> Void)?

    init(onDone: (() -> Void)? = nil) {
        self.onDone = onDone
    }

    var body: some View {
        NavigationStack {
            List {
                // Account
                Section("Account") {
                    if let user = authViewModel.currentUser {
                        HStack {
                            // Higher-contrast avatar: a solid fill with white
                            // initials under Increase Contrast, rather than green
                            // initials on a 20%-green wash (US-IOS106).
                            Circle()
                                .fill(contrast == .increased ? DailyOKColor.green700 : Color.green.opacity(0.2))
                                .frame(width: 40, height: 40)
                                .overlay {
                                    Text(String(user.displayName.prefix(1)).uppercased())
                                        .fontWeight(.bold)
                                        .foregroundStyle(contrast == .increased ? .white : .green)
                                }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(user.displayName)
                                    .font(.body)
                                Text(user.email ?? "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }

                // Link Apple ID
                Section {
                    if authViewModel.hasLinkedApple {
                        Label("Apple ID Linked", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        SignInWithAppleButton(.continue) { request in
                            authViewModel.configureAppleLinkRequest(request)
                        } onCompletion: { result in
                            Task { await authViewModel.linkAppleID(result) }
                        }
                        .signInWithAppleButtonStyle(
                            colorScheme == .dark ? .white : .black
                        )
                        .frame(height: 44)
                        .disabled(authViewModel.isLinkingApple)

                        if authViewModel.isLinkingApple {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        }
                    }

                    if let message = authViewModel.linkAppleMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(
                                authViewModel.hasLinkedApple ? .green : .red
                            )
                    }
                } header: {
                    Text("Apple ID")
                } footer: {
                    if !authViewModel.hasLinkedApple {
                        Text("Link your Apple ID so you can use Sign in with Apple to access this account.")
                    }
                }

                // Subscription — owners only
                if isOwner {
                    Section("Subscription") {
                        HStack {
                            Text("Current Plan")
                            Spacer()
                            Text(subscriptionService.currentTier.displayName)
                                .foregroundStyle(.secondary)
                        }

                        if subscriptionService.currentTier != .free {
                            // Active subscriber: open Apple's system management sheet
                            // (cancel/change plan) rather than the marketing paywall.
                            Button("Manage Subscription") {
                                showManageSubscriptions = true
                            }
                        } else {
                            NavigationLink("View Plans") {
                                SubscriptionView()
                            }
                        }

                        Button {
                            Task { await restorePurchases() }
                        } label: {
                            HStack {
                                Text("Restore Purchases")
                                Spacer()
                                if isRestoring {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isRestoring || subscriptionService.isLoading)
                    }
                }

                // Notifications
                Section("Notifications") {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack {
                            Label("Notification Settings", systemImage: "bell.badge")
                            Spacer()
                            Image(systemName: "arrow.up.forward.app")
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        }
                    }
                    .accessibilityHint("Opens iOS Settings to manage notifications for Daily OK")

                    if isOwner && !isSolo {
                        Toggle(isOn: $liveActivitiesEnabled) {
                            Label("Live Activity for Missed Check-ins", systemImage: "bell.and.waves.left.and.right")
                        }
                        .tint(DailyOKColor.green500)
                        .onChange(of: liveActivitiesEnabled) { _, enabled in
                            if !enabled { EscalationActivityManager.endAll() }
                        }

                        NavigationLink {
                            CaregiverDigestView()
                        } label: {
                            Label("Daily Summary", systemImage: "envelope.badge")
                        }
                    }
                }

                soloEntrySection

                Section("Devices") {
                    NavigationLink {
                        WatchSetupGuideView()
                    } label: {
                        Label("Set Up Apple Watch", systemImage: "applewatch")
                    }
                }

                // Feedback
                Section {
                    Toggle(isOn: $appState.hapticsEnabled) {
                        Label("Haptic Feedback", systemImage: "waveform.path")
                    }
                    .tint(DailyOKColor.green500)
                } header: {
                    Text("Feedback")
                } footer: {
                    Text("Subtle taps on navigation and buttons. Success and error notifications always fire.")
                }

                // Data & Privacy
                Section("Data & Privacy") {
                    Button {
                        Task { await exportUserData() }
                    } label: {
                        HStack {
                            Label("Export My Data", systemImage: "square.and.arrow.up")
                            Spacer()
                            if isExportingData {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isExportingData)

                    NavigationLink {
                        DataRetentionView()
                    } label: {
                        Label("Data Retention", systemImage: "clock.arrow.circlepath")
                    }
                }

                // About
                Section("About") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
                            .foregroundStyle(.secondary)
                    }

                    Link("Privacy Policy", destination: URL(string: "https://dailyok.net/privacy")!)
                    Link("Terms of Service", destination: URL(string: "https://dailyok.net/terms")!)
                }

                // Sign Out
                Section {
                    Button("Sign Out", role: .destructive) {
                        showSignOutConfirmation = true
                    }
                }

                // Delete Account
                Section {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        HStack {
                            Text("Delete Account")
                            Spacer()
                            if isDeleting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isDeleting)
                } footer: {
                    if subscriptionService.currentTier != .free {
                        Text("Permanently deletes your account, family, and all associated data. This cannot be undone. Deleting your account does not cancel your App Store subscription — cancel it in Manage Subscription.")
                    } else {
                        Text("Permanently deletes your account, family, and all associated data. This cannot be undone.")
                    }
                }
            }
            .readableContentWidth()
            .scrollContentBackground(.hidden)
            .background(AmbientBackground(tone: .neutral))
            .navigationTitle("Settings")
            .toolbar {
                if let onDone {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done", action: onDone)
                    }
                }
            }
            .alert("Sign Out", isPresented: $showSignOutConfirmation) {
                Button("Sign Out", role: .destructive) {
                    DailyOKHaptics.warning()
                    Task { await authViewModel.signOut() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Are you sure you want to sign out? You'll need to sign in again to access your family.")
            }
            .alert("Delete Account", isPresented: $showDeleteConfirmation) {
                // Require the user to type DELETE so this irreversible action
                // can't be triggered by a single mistaken tap.
                TextField("Type DELETE to confirm", text: $deleteConfirmText)
                    .textInputAutocapitalization(.characters)
                Button("Delete Everything", role: .destructive) {
                    DailyOKHaptics.warning()
                    deleteConfirmText = ""
                    Task { await deleteAccount() }
                }
                .disabled(deleteConfirmText != "DELETE")
                if subscriptionService.currentTier != .free {
                    // Deleting the account can't cancel an App Store
                    // subscription — offer Apple's management sheet instead of
                    // letting billing continue unnoticed.
                    Button("Manage Subscription") {
                        deleteConfirmText = ""
                        showManageSubscriptions = true
                    }
                }
                Button("Cancel", role: .cancel) { deleteConfirmText = "" }
            } message: {
                // A single Text: alert messages only render Text reliably.
                Text(subscriptionService.currentTier != .free
                     ? LocalizedStringKey("This will permanently delete your account, your family group, all check-in history, and remove all members. It does NOT cancel your App Store subscription — tap Manage Subscription to cancel it first, or you may keep being billed. Type DELETE to confirm. This action cannot be undone.")
                     : LocalizedStringKey("This will permanently delete your account, your family group, all check-in history, and remove all members. Type DELETE to confirm. This action cannot be undone."))
            }
            .task {
                await authViewModel.checkAppleLinkStatus()
            }
            .sheet(isPresented: $showExportSheet) {
                if let data = exportedData {
                    ShareLink(item: data) {
                        Label("Share Exported Data", systemImage: "square.and.arrow.up")
                    }
                    .presentationDetents([.medium])
                    .dailyokGlassSheet(style: .regular)
                }
            }
            .manageSubscriptionsSheet(isPresented: $showManageSubscriptions)
            // Restore Purchases result: restored / nothing found / error.
            .alert(
                Text(restoreOutcome?.alertTitle ?? ""),
                isPresented: Binding(
                    get: { restoreOutcome?.alertTitle != nil },
                    set: { if !$0 { restoreOutcome = nil } }
                ),
                presenting: restoreOutcome
            ) { _ in
                Button("OK", role: .cancel) {
                    restoreOutcome = nil
                    subscriptionService.errorMessage = nil
                }
            } message: { outcome in
                Text(outcome.alertMessage)
            }
            // settingsError is set on Export / Delete Account / not-signed-in but
            // was rendered nowhere — a silently-failed Delete Account is serious.
            // Surface it (VoiceOver announces alerts) — US-IOS094.
            .alert("Something went wrong", isPresented: Binding(
                get: { settingsError != nil },
                set: { if !$0 { settingsError = nil } }
            ), presenting: settingsError) { _ in
                Button("OK", role: .cancel) { settingsError = nil }
            } message: { message in
                Text(message)
            }
        }
    }

    /// The way into 'For myself' for someone who already has a family of their own.
    @ViewBuilder
    private var soloEntrySection: some View {
        if isOwner && !isSolo {
            Section {
                Button {
                    appState.isSettingUpSolo = true
                } label: {
                    Label("Check in for myself", systemImage: "person.fill.checkmark")
                }
            } footer: {
                Text("Check in every day yourself, and have a friend alerted if you miss one. This works while nobody else checks in to your family.")
            }
        }
    }

    @State private var settingsError: String?

    private func exportUserData() async {
        guard let session = try? await SupabaseService.shared.client.auth.session else {
            settingsError = DailyOKError.auth("Not signed in").localizedDescription
            return
        }
        isExportingData = true
        do {
            let response = try await SupabaseService.shared.client
                .rpc("export_user_data", params: ["p_user_id": session.user.id.uuidString])
                .execute()

            let jsonObject = try JSONSerialization.jsonObject(with: response.data)
            let jsonData = try JSONSerialization.data(withJSONObject: jsonObject, options: [.prettyPrinted, .sortedKeys])
            if let jsonString = String(data: jsonData, encoding: .utf8) {
                exportedData = jsonString
                showExportSheet = true
            } else {
                // Encoding failed (non-UTF8) — surface it instead of leaving the
                // button looking like it did nothing.
                settingsError = "Couldn't prepare your data for export. Please try again."
            }
        } catch {
            settingsError = DailyOKError.network(error).localizedDescription
        }
        isExportingData = false
    }

    private func restorePurchases() async {
        guard !isRestoring else { return }
        isRestoring = true
        let outcome = await subscriptionService.restorePurchases()
        isRestoring = false
        restoreOutcome = outcome
    }

    private func deleteAccount() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        guard let session = try? await SupabaseService.shared.client.auth.session else {
            settingsError = DailyOKError.auth("Not signed in").localizedDescription
            return
        }
        do {
            try await SupabaseService.shared.client
                .rpc("delete_user_account", params: ["p_user_id": session.user.id.uuidString])
                .execute()
            await authViewModel.signOut()
        } catch {
            settingsError = DailyOKError.network(error).localizedDescription
        }
    }
}

// MARK: - Data Retention Settings

struct DataRetentionView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var retentionDays: Int = 365
    @State private var isLoading = true
    @State private var showSaved = false
    @State private var errorMessage: String?
    /// True when the current value couldn't be read. We must NOT let the user
    /// Save in this state — saving would clobber the real server value with the
    /// 365 default (US-IOS094).
    @State private var loadFailed = false

    private let retentionOptions = [90, 180, 365, 730]

    var body: some View {
        List {
            Section {
                Picker("Keep check-in data for", selection: $retentionDays) {
                    Text("90 days").tag(90)
                    Text("6 months").tag(180)
                    Text("1 year").tag(365)
                    Text("2 years").tag(730)
                }
            } footer: {
                Text("Check-in records older than this will be automatically deleted. Default is 1 year.")
            }

            if loadFailed {
                Section {
                    Label("Couldn't load your current setting.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Button("Retry") {
                        Task { await loadRetention() }
                    }
                }
            }

            Section {
                Button("Save") {
                    Task { await saveRetention() }
                }
                // Block Save while loading or after a failed load so we don't
                // overwrite the real server value with the default (US-IOS094).
                .disabled(isLoading || loadFailed)
            }
        }
        .scrollContentBackground(.hidden)
        .background(AmbientBackground(tone: .neutral))
        .navigationTitle("Data Retention")
        .overlay {
            if showSaved {
                Text("Saved")
                    .font(.headline)
                    .padding()
                    .background(.green, in: Capsule())
                    .foregroundStyle(.white)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityHidden(true) // announced via UIAccessibility.post
            }
        }
        .alert("Couldn't Save", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .task { await loadRetention() }
        // Reload on foreground so a value changed elsewhere isn't re-saved stale
        // (US-IOS111).
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active { Task { await loadRetention() } }
        }
    }

    private func loadRetention() async {
        isLoading = true
        loadFailed = false
        guard let family = try? await FamilyService.shared.getFamily() else {
            loadFailed = true
            isLoading = false
            return
        }
        // Read current retention from family record
        do {
            struct FamilyRetention: Codable {
                let dataRetentionDays: Int
                enum CodingKeys: String, CodingKey {
                    case dataRetentionDays = "data_retention_days"
                }
            }
            let result: FamilyRetention = try await SupabaseService.shared.client
                .from("families")
                .select("data_retention_days")
                .eq("id", value: family.id.uuidString)
                .single()
                .execute()
                .value
            retentionDays = result.dataRetentionDays
        } catch {
            // Don't silently fall back to the default and then let Save clobber
            // the real server value — flag the failure and block Save.
            loadFailed = true
        }
        isLoading = false
    }

    private func saveRetention() async {
        guard let family = try? await FamilyService.shared.getFamily() else { return }
        do {
            try await SupabaseService.shared.client
                .from("families")
                .update(["data_retention_days": retentionDays])
                .eq("id", value: family.id.uuidString)
                .execute()

            DailyOKHaptics.success()
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Saved"))
            withAnimation {
                showSaved = true
            }
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation {
                showSaved = false
            }
        } catch {
            Log.settings.error("Failed to save retention: \(error.localizedDescription, privacy: .public)")
            DailyOKHaptics.error()
            errorMessage = DailyOKError.network(error).localizedDescription
            UIAccessibility.post(notification: .announcement, argument: String(localized: "Couldn't save data retention"))
        }
    }
}

struct SubscriptionView: View {
    @ObservedObject private var subscriptionService = SubscriptionService.shared
    @State private var showErrorAlert = false
    @State private var restoreOutcome: RestoreOutcome?
    /// Plans whose intro offer is a free trial the user is eligible for, per
    /// StoreKit. Only these rows state a trial — never promise one we can't
    /// verify (US-LEG006).
    @State private var freeTrialEligibleIDs: Set<String> = []

    /// Subscription plans only — exclude add-on SKUs, which aren't standalone
    /// plans and shouldn't render as "Subscribe" rows in the main paywall list.
    private var planProducts: [Product] {
        subscriptionService.products.filter {
            $0.id != SubscriptionService.ProductIDs.addonReceiver &&
            $0.id != SubscriptionService.ProductIDs.addonViewer
        }
    }

    private static let paywallFeatures: [PaywallFeature] = [
        PaywallFeature(
            systemImage: "person.2.fill",
            title: "Room for your circle",
            description: "Caregiver: 1 Receiver + 3 Viewers. Family: 3 Receivers + 5 Viewers. Family+: 6 Receivers + 10 Viewers."
        ),
        PaywallFeature(
            systemImage: "bell.badge.fill",
            title: "Smart escalation alerts",
            description: "If a check-in is missed, the right person hears about it right away."
        ),
        PaywallFeature(
            systemImage: "chart.line.uptrend.xyaxis",
            title: "Pattern insights",
            description: "Spot mood and timing trends across the family at a glance."
        ),
        PaywallFeature(
            systemImage: "icloud.fill",
            title: "Check-in history",
            description: "Up to 90 days on Caregiver, 1 year on Family, and no plan cap on Family+. Records are deleted after the period you choose in Data Retention."
        ),
        PaywallFeature(
            systemImage: "lock.shield.fill",
            title: "Privacy-first by design",
            description: "Encrypted in transit (TLS 1.2+) and at rest, row-level access controls, and only the data we need."
        )
    ]

    /// Real annual savings vs. paying monthly for the same tier, computed from
    /// StoreKit prices (never hardcoded — App Store guideline 3.1). Returns nil
    /// for monthly products or when the matching monthly SKU hasn't loaded.
    private func annualSavingsPercent(for product: Product) -> Int? {
        let monthlyID: String?
        switch product.id {
        case SubscriptionService.ProductIDs.caregiverYearly: monthlyID = SubscriptionService.ProductIDs.caregiverMonthly
        case SubscriptionService.ProductIDs.familyYearly: monthlyID = SubscriptionService.ProductIDs.familyMonthly
        case SubscriptionService.ProductIDs.familyPlusYearly: monthlyID = SubscriptionService.ProductIDs.familyPlusMonthly
        default: return nil
        }
        guard let monthlyID,
              let monthly = subscriptionService.products.first(where: { $0.id == monthlyID })
        else { return nil }
        let annualIfMonthly = monthly.price * Decimal(12)
        guard annualIfMonthly > 0 else { return nil }
        let saved = (annualIfMonthly - product.price) / annualIfMonthly
        let pct = NSDecimalNumber(decimal: saved * Decimal(100)).intValue
        return pct > 0 ? pct : nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PaywallFeatureCarousel(features: Self.paywallFeatures)
                    .padding(.top, 12)

                if subscriptionService.isLoading && planProducts.isEmpty {
                    ProgressView("Loading plans…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if planProducts.isEmpty {
                    // Load failed or no plans available — give the user a way out
                    // instead of a blank paywall.
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        // Load-failed state only — keep this distinct from the
                        // purchase-failed alert so the same error isn't shown
                        // twice (US-IOS096).
                        Text("Subscription options are unavailable right now.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Try Again") {
                            Task { await subscriptionService.loadProducts() }
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 32)
                } else {
                    VStack(spacing: 12) {
                        ForEach(planProducts, id: \.id) { product in
                            planRow(product)
                        }
                    }
                    .padding(.horizontal, 16)

                    renewalDisclosure
                        .padding(.horizontal, 16)

                    Button {
                        Task { await restore() }
                    } label: {
                        Text("Restore Purchases")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .disabled(subscriptionService.isLoading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                }
            }
            .readableContentWidth()
        }
        .background(AmbientBackground(tone: .warm))
        .navigationTitle("Subscription")
        .task { await subscriptionService.loadProducts() }
        .task(id: planProducts.map(\.id)) { await refreshFreeTrialEligibility() }
        .alert("Subscription", isPresented: $showErrorAlert, presenting: subscriptionService.errorMessage) { _ in
            Button("OK", role: .cancel) { subscriptionService.errorMessage = nil }
        } message: { message in
            Text(message)
        }
        .alert(
            Text(restoreOutcome?.alertTitle ?? ""),
            isPresented: Binding(
                get: { restoreOutcome?.alertTitle != nil },
                set: { if !$0 { restoreOutcome = nil } }
            ),
            presenting: restoreOutcome
        ) { _ in
            Button("OK", role: .cancel) {
                restoreOutcome = nil
                subscriptionService.errorMessage = nil
            }
        } message: { outcome in
            Text(outcome.alertMessage)
        }
    }

    @ViewBuilder
    private func planRow(_ product: Product) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(product.displayName)
                    .font(.headline)
                Spacer()
                if let pct = annualSavingsPercent(for: product) {
                    AnnualSavingsBadge(percentSaved: pct)
                }
                Text(product.displayPrice)
                    .fontWeight(.semibold)
            }

            Text(product.description)
                .font(.caption)
                .foregroundStyle(.secondary)

            // Frame every row relative to the active tier so a subscriber sees
            // "Current Plan" / "Upgrade" / "Switch" instead of an undifferentiated
            // "Subscribe" on every tier (US-IOS096).
            switch subscriptionService.relation(forProductID: product.id) {
            case .current:
                Text("Current Plan")
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundStyle(.green)
            case .upgrade:
                Button("Upgrade") { Task { await subscribe(product) } }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(subscriptionService.isLoading)
            case .switchPlan:
                Button("Switch to this plan") { Task { await subscribe(product) } }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .disabled(subscriptionService.isLoading)
            case .none:
                Button("Subscribe") { Task { await subscribe(product) } }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(subscriptionService.isLoading)
            }

            // Auto-renewal terms adjacent to the purchase button (US-LEG006):
            // price, billing period, any eligible free trial, and auto-renewal.
            Text(renewalTerms(for: product))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    /// StoreKit-derived renewal line for one plan row.
    private func renewalTerms(for product: Product) -> String {
        let period = product.subscription.map {
            (value: $0.subscriptionPeriod.value, unit: $0.subscriptionPeriod.unit)
        }
        var freeTrial: (value: Int, unit: Product.SubscriptionPeriod.Unit)?
        if freeTrialEligibleIDs.contains(product.id),
           let offer = product.subscription?.introductoryOffer,
           offer.paymentMode == .freeTrial {
            freeTrial = (value: offer.period.value, unit: offer.period.unit)
        }
        return SubscriptionService.renewalTerms(
            displayPrice: product.displayPrice,
            period: period,
            freeTrial: freeTrial
        )
    }

    /// Full auto-renewal disclosure plus Terms of Use (EULA) and Privacy Policy
    /// links, shown under the plan list and never collapsed (US-LEG006, App
    /// Store guideline 3.1.2). Wording mirrors dailyok.net/terms.
    private var renewalDisclosure: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Payment is charged to your Apple ID at confirmation of purchase, or when a free trial ends. Subscriptions renew automatically at the same price and billing period unless cancelled at least 24 hours before the end of the current period; renewal is charged within the 24 hours before the period ends. A free trial converts to a paid subscription unless you cancel at least 24 hours before it ends. Manage or cancel anytime in your Apple ID account settings (Settings > your name > Subscriptions).")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Stack the links vertically at large Dynamic Type sizes rather
            // than truncating them.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { legalLinks }
                VStack(alignment: .leading, spacing: 8) { legalLinks }
            }
            .font(.footnote.weight(.medium))
            .tint(.green)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var legalLinks: some View {
        Link("Terms of Use (EULA)", destination: URL(string: "https://dailyok.net/terms")!)
        Link("Privacy Policy", destination: URL(string: "https://dailyok.net/privacy")!)
    }

    /// Ask StoreKit which plans' free-trial intro offers this Apple ID can
    /// still redeem, so the paywall only states trials that will apply.
    private func refreshFreeTrialEligibility() async {
        var eligible: Set<String> = []
        for product in planProducts {
            guard let subscription = product.subscription,
                  let offer = subscription.introductoryOffer,
                  offer.paymentMode == .freeTrial
            else { continue }
            if await subscription.isEligibleForIntroOffer {
                eligible.insert(product.id)
            }
        }
        freeTrialEligibleIDs = eligible
    }

    private func subscribe(_ product: Product) async {
        do {
            _ = try await subscriptionService.purchase(product)
        } catch {
            subscriptionService.errorMessage = String(localized: "Purchase couldn't be completed. Please try again.")
            Log.subscription.error("Purchase failed: \(error.localizedDescription, privacy: .public)")
        }
        // Surface any message the service set (failure, pending, sync-pending).
        if subscriptionService.errorMessage != nil {
            showErrorAlert = true
        }
    }

    private func restore() async {
        // Same outcome → alert mapping as Settings' Restore Purchases, so
        // success and "nothing found" are reported too, not just errors.
        restoreOutcome = await subscriptionService.restorePurchases()
    }
}
