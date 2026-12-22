import UIKit
import UserNotifications
import os

/// Where a tapped notification action should route. Extracted from the
/// `didReceive` handler so the action-identifier → behavior mapping is a pure,
/// unit-testable function (US-IOS110) instead of an inline switch buried in a
/// UNUserNotificationCenterDelegate callback.
enum NotificationRoute: Equatable {
    /// A check-in response of the given type (I'm OK / Need Help / Call Me).
    case checkIn(CheckInResponseType)
    /// Defer escalation without opening the app.
    case snooze
    /// Owner taps "Call Now" on an urgent alert.
    case callReceiver
    /// Owner/viewer taps "View Details" on a location, battery or missed
    /// check-in alert — open the app on the dashboard.
    case viewDetails
    /// Body tap / default action — open the app (and confirm delivery).
    case openApp
    /// An action this build doesn't handle.
    case none

    /// Map a `UNNotificationResponse.actionIdentifier` to a route. Mirrors the
    /// categories registered in `registerNotificationCategories()`.
    static func route(for actionIdentifier: String) -> NotificationRoute {
        switch actionIdentifier {
        case "CHECKIN_OK_ACTION": return .checkIn(.ok)
        case "CHECKIN_NEED_HELP_ACTION": return .checkIn(.needHelp)
        case "CHECKIN_CALL_ME_ACTION": return .checkIn(.callMe)
        case "CHECKIN_SNOOZE_ACTION": return .snooze
        case "CALL_RECEIVER_ACTION": return .callReceiver
        case "VIEW_LOCATION_ACTION": return .viewDetails
        case UNNotificationDefaultActionIdentifier: return .openApp
        default: return .none
        }
    }
}

/// The single column "Call Now" reads from `users`.
private struct ReceiverPhoneRow: Decodable {
    let phone: String?
}

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    /// Posted when a notification action asks for the dashboard. The delegate
    /// has no route to the SwiftUI environment, so ContentView observes this and
    /// moves the tab — the same bridge the app already uses for offline-sync
    /// completion.
    static let showDashboardRequested = Notification.Name("DailyOK.showDashboardRequested")

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        registerNotificationCategories()
        // Heartbeat is started/stopped with the authenticated session lifecycle
        // (see AuthViewModel.checkSession / signOut and the scene background
        // handler) rather than unconditionally at launch, so a signed-out user
        // doesn't keep heart-beating.

        // Activate the Apple Watch session so the wrist app receives the latest
        // check-in snapshot and can report wrist check-ins back to the phone.
        PhoneWatchSync.shared.activate()

        // Observe wrist check-ins for the app lifetime. The hand-off was fully
        // wired (watch -> didReceiveWatchCheckIn) but nothing listened, so a
        // wrist check-in was invisible to the phone: its snapshot still said
        // not-checked-in (could re-escalate) and the widgets didn't update
        // (US-IOS082). On notify, optimistically mark today done (this also
        // reloads all widget timelines + re-syncs the watch) and broadcast a
        // refresh so a foregrounded receiver view reloads its status.
        NotificationCenter.default.addObserver(
            forName: PhoneWatchSync.didReceiveWatchCheckIn,
            object: nil,
            queue: .main
        ) { _ in
            SharedCheckInPublisher.markCheckedIn(at: Date())
        }

        // Sync access token to shared App Group for Notification Service Extension
        Task { await SupabaseService.shared.syncAccessTokenToExtension() }

        // Register for remote notifications at cold launch when permission is
        // already granted (reinstall / restore-from-backup, where no new
        // permission prompt fires and the initial scenePhase transition may not
        // re-trigger registration). Idempotent with the resume-path
        // registration — APNs returns the same token and registerToken upserts —
        // so this just guarantees an already-granted user gets a live token
        // without first having to background and foreground the app (US-IOS121).
        Task {
            if await PushNotificationService.shared.checkPermissionStatus() == .authorized {
                await MainActor.run {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
        }

        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        Task {
            do {
                try await PushNotificationService.shared.registerToken(token)
            } catch {
                Log.push.error("Token registration failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Log.push.error("Failed to register for remote notifications: \(error.localizedDescription, privacy: .public)")
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Confirm delivery when notification arrives on device — unless the
        // Notification Service Extension already did. It runs first for every
        // check-in push (mutable-content: 1) and flags the content once the
        // server accepted its confirmation, so sending again here was a
        // duplicate request on every foreground notification. confirm-delivery
        // is idempotent either way; this remains the backstop when the
        // extension couldn't confirm (no mirrored session, offline, timeout).
        let userInfo = notification.request.content.userInfo
        if let requestId = userInfo["checkin_request_id"] as? String,
           !Self.extensionConfirmedDelivery(userInfo) {
            Task {
                await CheckInService.shared.confirmDelivery(checkinRequestId: requestId)
            }
        }
        if notification.request.content.categoryIdentifier == "CHECKIN_REQUEST" {
            Task { @MainActor in
                NotificationCenter.default.post(name: ReceiverCheckInAftermath.didReceiveRequest, object: nil)
            }
        }
        completionHandler([.banner, .sound, .badge])
    }

    /// userInfo key the Notification Service Extension sets (to `true`) once
    /// its confirm-delivery call got a 2xx. Local only — the server never sends
    /// it. Must match DailyOKNotificationService/NotificationService.swift.
    nonisolated static let deliveryConfirmedByExtensionKey = "delivery_confirmed_by_nse"

    nonisolated static func extensionConfirmedDelivery(_ userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo[deliveryConfirmedByExtensionKey] as? Bool) == true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo

        switch NotificationRoute.route(for: response.actionIdentifier) {
        case .checkIn(let responseType):
            // "I'm OK" runs in the background now. iOS keeps the app alive only
            // until completionHandler is called, so call it when the check-in
            // has actually been sent (or queued) — not before.
            Task { @MainActor in
                // A background action gets roughly 30 seconds. Ask for the
                // standard extra time so a slow network can still finish or
                // fall back to the offline queue instead of being cut off.
                let taskId = UIApplication.shared.beginBackgroundTask(withName: "notification-check-in")
                await handleCheckInFromNotification(userInfo: userInfo, responseType: responseType)
                completionHandler()
                if taskId != .invalid { UIApplication.shared.endBackgroundTask(taskId) }
            }
            return
        case .snooze:
            // Same for the background snooze: calling completionHandler first
            // let iOS suspend the app before the snooze reached the server.
            Task { @MainActor in
                await handleSnoozeFromNotification(userInfo: userInfo)
                completionHandler()
            }
            return
        case .callReceiver:
            handleCallReceiver(userInfo: userInfo)
        case .viewDetails:
            Self.keepAlertTap(userInfo)
            // The action carries `.foreground`, so iOS is already opening the
            // app; make sure it lands on the dashboard rather than wherever the
            // owner last was. Previously this fell through to `.none` and the
            // button opened the app to a stale screen.
            NotificationCenter.default.post(name: AppDelegate.showDashboardRequested, object: nil)
        case .openApp:
            Self.keepAlertTap(userInfo)
            // User tapped notification body — open app and confirm delivery
            // (skipped when the extension already confirmed it).
            if let requestId = userInfo["checkin_request_id"] as? String,
               !Self.extensionConfirmedDelivery(userInfo) {
                Task { await CheckInService.shared.confirmDelivery(checkinRequestId: requestId) }
            }
        case .none:
            break
        }

        completionHandler()
    }

    // MARK: - Private

    /// For WatchOverPresenter, which opens the person the alert is about.
    private nonisolated static func keepAlertTap(_ userInfo: [AnyHashable: Any]) {
        guard let tap = AlertTap(userInfo: userInfo) else { return }
        Task { @MainActor in AlertTapInbox.shared.pending = tap }
    }

    private func registerNotificationCategories() {
        // Background: one tap on the Lock Screen checks in without opening the
        // app. It used to be `.foreground`, which opened the app on a home screen
        // still showing "I'm OK" while the check-in was in flight, so receivers
        // tapped twice. The session is readable while locked
        // (AfterFirstUnlock), so no unlock is needed either.
        let okAction = UNNotificationAction(
            identifier: "CHECKIN_OK_ACTION",
            title: "I'm OK ✓",
            options: []
        )

        let needHelpAction = UNNotificationAction(
            identifier: "CHECKIN_NEED_HELP_ACTION",
            title: "I Need Help",
            options: [.foreground, .destructive]
        )

        let callMeAction = UNNotificationAction(
            identifier: "CHECKIN_CALL_ME_ACTION",
            title: "Call Me",
            options: [.foreground]
        )

        // Background snooze — defers escalation without opening the app.
        let snoozeAction = UNNotificationAction(
            identifier: "CHECKIN_SNOOZE_ACTION",
            title: "Remind me in 15 min",
            options: []
        )

        let checkinCategory = UNNotificationCategory(
            identifier: "CHECKIN_REQUEST",
            actions: [okAction, snoozeAction, needHelpAction, callMeAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        // Urgent alert category for owners (call me / need help alerts)
        let callNowAction = UNNotificationAction(
            identifier: "CALL_RECEIVER_ACTION",
            title: "Call Now",
            options: [.foreground]
        )

        let urgentAlertCategory = UNNotificationCategory(
            identifier: "URGENT_ALERT",
            actions: [callNowAction],
            intentIdentifiers: [],
            options: []
        )

        // Kid-mode responses to a parent: "pick me up", "can I stay longer".
        // The server has always sent `category: "KID_RESPONSE"` and the app has
        // never registered it, so the parent got a bare banner with no way to
        // act — on a message whose whole point is that their child wants
        // something now. The payload carries `receiver_id`, which is what
        // CALL_RECEIVER_ACTION needs.
        let kidResponseCategory = UNNotificationCategory(
            identifier: "KID_RESPONSE",
            actions: [callNowAction],
            intentIdentifiers: [],
            options: []
        )

        // Location/battery alert category for owners
        let viewLocationAction = UNNotificationAction(
            identifier: "VIEW_LOCATION_ACTION",
            title: "View Details",
            options: [.foreground]
        )

        let locationAlertCategory = UNNotificationCategory(
            identifier: "LOCATION_ALERT",
            actions: [viewLocationAction],
            intentIdentifiers: [],
            options: []
        )

        UNUserNotificationCenter.current().setNotificationCategories([
            checkinCategory,
            urgentAlertCategory,
            kidResponseCategory,
            locationAlertCategory,
        ])
    }

    private func handleCallReceiver(userInfo: [AnyHashable: Any]) {
        // Look up the receiver's phone number and initiate a call
        guard let receiverIdString = userInfo["receiver_id"] as? String,
              let receiverId = UUID(uuidString: receiverIdString) else { return }

        Task {
            do {
                // Fetch receiver's phone number. Decoded into a phone-only row:
                // `AppUser` requires display_name/role/created_at/updated_at,
                // none of which this select returns, so decoding it always threw
                // and "Call Now" never dialed.
                let users: [ReceiverPhoneRow] = try await SupabaseService.shared.client
                    .from("users")
                    .select("phone")
                    .eq("id", value: receiverId.uuidString)
                    .limit(1)
                    .execute()
                    .value

                guard let phone = users.first?.phone, !phone.isEmpty else {
                    Log.general.error("No phone number found for receiver")
                    return
                }

                // Normalize to tel:// URL format
                let cleaned = phone.replacingOccurrences(of: "[^0-9+]", with: "", options: .regularExpression)
                guard let telURL = URL(string: "tel://\(cleaned)") else { return }

                await MainActor.run {
                    UIApplication.shared.open(telURL)
                }
            } catch {
                // Don't let an urgent "Call Now" action silently no-op on a query
                // failure (offline / RLS) — the previous bare `try` discarded the
                // throw entirely.
                Log.general.error("Call-receiver lookup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    @MainActor
    private func handleSnoozeFromNotification(userInfo: [AnyHashable: Any]) async {
        if let requestIdString = userInfo["checkin_request_id"] as? String,
           let requestId = UUID(uuidString: requestIdString) {
            // Defer escalation server-side (best-effort; bounded server-side).
            do {
                try await CheckInService.shared.snoozeCheckIn(requestId: requestId)
            } catch {
                Log.checkIn.error("Notification snooze failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        // Re-arm the local fallback reminder regardless, so the receiver is
        // nudged again in 15 minutes even if the snooze POST didn't land.
        await PushNotificationService.shared.scheduleLocalCheckinFallback(
            at: Date().addingTimeInterval(15 * 60),
            isKidMode: false
        )
    }

    /// The family this device's receiver checks in to, without a network call:
    /// from the shared snapshot the app publishes on every status load. The
    /// offline path used to call FamilyService.getFamily(), which needs the
    /// network — so exactly the check-ins that needed queueing were dropped.
    @MainActor
    private func cachedReceiverFamilyId() -> UUID? {
        SharedCheckInStore.load().flatMap { UUID(uuidString: $0.familyId) }
    }

    @MainActor
    private func handleCheckInFromNotification(userInfo: [AnyHashable: Any], responseType: CheckInResponseType) async {
        // Which scheduled window this notification is chasing (US-IOS138). Used
        // ONLY where the server can't read it off the request: online,
        // respondToCheckIn identifies the check-in by request id and the server
        // reads the slot from the request itself, which is authoritative.
        let slotKey = userInfo["slot_key"] as? String

        // From the Lock Screen the app runs in the background with roughly 30s
        // before iOS suspends it. Bound ALL the network work below by one
        // overall deadline; when it passes, the "I'm OK" is queued offline
        // instead of being cut off mid-request. In the foreground (an
        // urgent `.foreground` action, or a banner action while the app is
        // open) nothing suspends us, so the normal retries run unbounded.
        let deadline: Date? = UIApplication.shared.applicationState == .active
            ? nil
            : Date().addingTimeInterval(NetworkRetry.backgroundActionBudget)

        guard let requestId = userInfo["checkin_request_id"] as? String else {
            // The app's own local fallback reminder carries no request id. Its
            // "I'm OK" used to do nothing at all (masked while the action opened
            // the app); check in directly instead.
            await checkInWithoutRequest(responseType: responseType, slotKey: slotKey, deadline: deadline)
            return
        }

        do {
            // Location only when the app is on screen. From a Lock Screen tap
            // the app runs in the background, where a location fix can take up
            // to its 15s timeout (or never come with While-Using permission) —
            // time the check-in itself needs.
            let location = UIApplication.shared.applicationState == .active
                ? await LocationService.shared.getCurrentLocation()
                : nil

            UIDevice.current.isBatteryMonitoringEnabled = true
            let batteryLevel = UIDevice.current.batteryLevel
            let battery: Double? = batteryLevel >= 0 ? Double(batteryLevel) : nil

            // On deadline this throws NetworkError.deadlineExceeded, which has
            // no HTTP status, so the catch below queues it offline.
            try await NetworkRetry.withDeadline(deadline) {
                try await CheckInService.shared.respondToCheckIn(
                    requestId: requestId,
                    source: .notification,
                    responseType: responseType,
                    location: location,
                    batteryLevel: battery
                )
            }
            await ReceiverCheckInAftermath.record(at: Date())
        } catch {
            Log.checkIn.error("Notification check-in response failed: \(error.localizedDescription, privacy: .public)")
            // Every non-2xx means the response did NOT land: the server answers
            // an already-resolved request with 200 (it returns the existing
            // check-in), so there is no "rejected but fine" case to stay quiet
            // about. Previously only connectivity errors alerted, so a 5xx
            // after retries, a 401, a 404 or a pinning cancel left the
            // receiver believing their tap — even "I Need Help" — got through.
            guard responseType == .ok else {
                // Urgent response (need help / call me). Never queued for silent
                // later delivery — it must reach the owner live — so the
                // receiver must hear it didn't send, whatever the cause.
                await PushNotificationService.shared.presentCheckInResponseFailed(urgent: true)
                return
            }

            let status = Self.httpStatus(of: error)
            if status == 404 {
                // The request is gone (expired / cleaned up) but the receiver
                // still tapped "I'm OK" for today: check in directly against
                // the family from the shared snapshot. That path queues offline
                // on a connectivity failure and alerts on anything else.
                // Shares the same overall deadline (whatever is left of it).
                await checkInWithoutRequest(responseType: .ok, slotKey: slotKey, deadline: deadline)
            } else if let status, SyncDisposition.permanentRejectionStatuses.contains(status) {
                // 400/403/409/410/422: the server will reject this identically
                // forever, and the offline sync would drop a queued copy — so
                // queueing would only fake success. Tell the receiver.
                await PushNotificationService.shared.presentCheckInResponseFailed(urgent: false)
            } else if await queueOfflineCheckIn(slotKey: slotKey) {
                // Connectivity, background deadline, captive portal
                // (PinningError.trustUnevaluable), 5xx after retries, 401, 426,
                // pinning cancel:
                // persist so it syncs later (the sync path retries all of
                // these). The per-slot, per-day dedup on both the queue
                // (US-IOS137) and the edge function keeps this from duplicating
                // a phone check-in.
                await ReceiverCheckInAftermath.record(at: Date())
            } else {
                // Couldn't even persist it — don't let the receiver believe
                // their check-in landed.
                await PushNotificationService.shared.presentCheckInResponseFailed(urgent: false)
            }
        }
    }

    /// The edge function's HTTP status behind `error`, unwrapping the
    /// `DailyOKError.network(_)` / `.unknown(_)` that `respondToCheckIn` wraps
    /// every failure in. `nil` for a non-HTTP failure (connectivity, cancel).
    nonisolated private static func httpStatus(of error: Error) -> Int? {
        if let httpError = error as? EdgeFunctionsClient.HTTPError {
            return httpError.status
        }
        if let appError = error as? DailyOKError {
            switch appError {
            case .network(let inner), .unknown(let inner):
                return httpStatus(of: inner)
            default:
                return nil
            }
        }
        return nil
    }

    /// Queue an offline "I'm OK" for later sync. Needs no network: the family
    /// and receiver come from the shared snapshot. Returns whether it was saved.
    @MainActor
    private func queueOfflineCheckIn(slotKey: String?) async -> Bool {
        guard let snapshot = SharedCheckInStore.load(),
              let familyId = UUID(uuidString: snapshot.familyId),
              let receiverId = UUID(uuidString: snapshot.receiverId) else { return false }
        do {
            try OfflineCheckInService.shared.queueCheckIn(
                familyId: familyId,
                receiverId: receiverId,
                mood: nil,
                source: .notification,
                slotKey: slotKey
            )
            return true
        } catch {
            Log.checkIn.error("Failed to queue offline notification check-in: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Check in from a notification that isn't tied to a server request (the
    /// local fallback reminder).
    @MainActor
    private func checkInWithoutRequest(responseType: CheckInResponseType, slotKey: String?, deadline: Date? = nil) async {
        guard let familyId = cachedReceiverFamilyId() else {
            // Nothing to check in to on this device (not a receiver, or the app
            // has never loaded). The receiver must hear that it didn't send.
            await PushNotificationService.shared.presentCheckInResponseFailed(urgent: responseType != .ok)
            return
        }
        if responseType == .ok {
            do {
                // Past `deadline` this queues and throws NetworkError, below.
                _ = try await OfflineCheckInService.shared.performCheckIn(
                    familyId: familyId,
                    source: .notification,
                    slotKey: slotKey,
                    deadline: deadline
                )
                await ReceiverCheckInAftermath.record(at: Date())
            } catch is NetworkError {
                // Queued for sync by performCheckIn.
                await ReceiverCheckInAftermath.record(at: Date())
            } catch {
                Log.checkIn.error("Fallback-reminder check-in failed: \(error.localizedDescription, privacy: .public)")
                await PushNotificationService.shared.presentCheckInResponseFailed(urgent: false)
            }
        } else {
            // Need help / call me: must reach the owner live, never queued.
            do {
                _ = try await CheckInService.shared.checkIn(
                    familyId: familyId,
                    source: .notification,
                    responseType: responseType,
                    slotKey: slotKey
                )
                await ReceiverCheckInAftermath.record(at: Date())
            } catch {
                Log.checkIn.error("Fallback-reminder urgent response failed: \(error.localizedDescription, privacy: .public)")
                await PushNotificationService.shared.presentCheckInResponseFailed(urgent: true)
            }
        }
    }
}
