import SwiftUI
import os
import Supabase

/// What the "I need help" path calls outside the view model, as a seam so tests
/// can drive every outcome without a session or a network.
struct UrgentRequestDependencies {
    var resolveFamilyId: @MainActor () async throws -> UUID?
    var send: @MainActor (_ familyId: UUID, _ kind: UrgentRequestKind, _ slotKey: String?) async throws -> UrgentSendResult
    /// Runs only once somebody has been told.
    var recordSent: @MainActor () async -> Void
    var isOnline: @MainActor () -> Bool

    @MainActor
    static var live: UrgentRequestDependencies {
        UrgentRequestDependencies(
            resolveFamilyId: {
                if let snapshot = SharedCheckInStore.load(), let id = UUID(uuidString: snapshot.familyId) {
                    return id
                }
                let deadline = Date().addingTimeInterval(CheckInService.urgentSendBudget)
                return try await NetworkRetry.withDeadline(deadline) {
                    try await FamilyService.shared.getFamily()?.id
                }
            },
            send: { familyId, kind, slotKey in
                // Offline, one quick try is enough: the monitor may be wrong,
                // but waiting on backoff only delays "call someone".
                try await CheckInService.shared.sendUrgentResponse(
                    familyId: familyId,
                    responseType: kind.responseType,
                    slotKey: slotKey,
                    maxAttempts: OfflineCheckInService.shared.isOnline ? 3 : 1
                )
            },
            recordSent: { await ReceiverCheckInAftermath.record(at: Date()) },
            isOnline: { OfflineCheckInService.shared.isOnline }
        )
    }
}

@MainActor
final class ReceiverViewModel: ObservableObject {
    @Published var hasCheckedInToday = false
    @Published var isCheckingIn = false
    @Published var lastCheckIn: CheckIn?
    /// A failed CHECK-IN. The home screen pairs it with "Try Again", which
    /// checks in — so only check-in failures may set it.
    @Published var errorMessage: String? {
        didSet { ReviewPromptService.noteError(errorMessage) }
    }
    /// A failed snooze or undo. Shown without a retry button: "Try Again" on a
    /// failed snooze used to check the receiver in.
    @Published var actionMessage: String? {
        didSet { ReviewPromptService.noteError(actionMessage) }
    }
    /// Today's check-in is saved on this phone but not yet sent (offline). The
    /// home screen says so instead of "Your family has been notified".
    @Published var checkInSavedOffline = false
    @Published var familyId: UUID?
    @Published var isOffline = false
    @Published var pendingOfflineCount = 0
    @Published var receiverMode: ReceiverMode = .standard
    /// Senior "Simple Mode": extra-large, low-clutter, emoji-free check-in.
    @Published var simpleMode = false
    /// Speak/chime a confirmation on a successful check-in (low-vision support).
    @Published var audioConfirmationEnabled = false
    @Published var nextCheckInTime: Date?
    @Published var receiverSettings: ReceiverSettings?
    @Published var streakDays: Int = 0
    @Published var consistencyPercent: Int = 0
    /// True when the family is actively waiting on a response (a pending
    /// checkin_request exists) and the receiver hasn't checked in yet.
    @Published var hasPendingRequest = false
    /// The pending request's id (for snoozing), and whether the receiver can
    /// still snooze it (server caps the count at 3).
    @Published var pendingRequestId: UUID?
    @Published var canSnooze = false
    @Published var isSnoozing = false
    /// Set after a successful snooze so the UI can confirm ("Snoozed for 15 min").
    @Published var snoozeConfirmation: String?
    /// The request an "I'm OK" would still answer, as last read. Kept so that
    /// losing the connection doesn't hide the button again.
    private(set) var openRequest: CheckInRequest?
    /// Counts answers given or undone here. A load that began before the latest
    /// one read the server too early to say anything about it.
    private var answersGiven = 0
    /// Mood the receiver picked after checking in (optional, post-check-in).
    @Published var selectedMood: Mood?
    /// While set (and in the future), the just-recorded check-in can still be
    /// undone (US-IOS048). Cleared when the grace window lapses or undo runs.
    @Published var undoableUntil: Date?
    /// True while an undo network call is in flight.
    @Published var isUndoing = false

    /// Where the receiver's "I need help" / "Call me" request stands.
    @Published var urgentState: UrgentRequestState = .idle {
        didSet { if urgentState != .idle { ReviewPromptService.shared.recordTrouble(.helpRequest) } }
    }
    /// Who to phone if that request does not get through.
    @Published var urgentContact: UrgentContact?
    /// The week as last loaded, for the rating prompt. nil when it couldn't be read.
    private var loadedReviewWeek: ReviewWeek?
    private var urgentSentAt: Date?
    /// How long "sent" may stay up before the choices come back.
    static let urgentSentDisplaySeconds: TimeInterval = 10 * 60
    /// Overridden by tests; nil means the live services.
    var urgentDependencies: UrgentRequestDependencies?

    /// Minutes a snooze defers the request, and the server-side snooze cap.
    static let snoozeMinutes = 15
    private static let maxSnoozes = 3

    /// How long after checking in the receiver may undo an accidental tap.
    /// Kept just under the server-side grace so an in-window tap won't 409.
    static let undoGraceSeconds: TimeInterval = 150

    private let offlineService = OfflineCheckInService.shared
    private var loadTask: Task<Void, Never>?
    /// The receiver's own family_member id, so they can self-serve display
    /// preferences (Simple Mode, spoken confirmation) without an owner.
    private var receiverMemberId: UUID?
    /// The receiver's account timezone (users.timezone), captured on load so the
    /// "next check-in" / local-fallback computation buckets in the same zone the
    /// status query and streak chips use — not the device zone, which can differ
    /// when the receiver travels or has a mismatched account timezone.
    private var receiverTimezone: String?

    /// Whether to show the optional "how are you feeling?" picker after a
    /// check-in: enabled in settings, an online check-in row exists to attach to,
    /// and no mood has been recorded yet.
    var shouldPromptForMood: Bool {
        guard !checkInSavedOffline, receiverSettings?.moodTrackingEnabled == true else { return false }
        guard let checkIn = lastCheckIn, checkIn.mood == nil, !lastResponseWasUrgent else { return false }
        return selectedMood == nil
    }

    /// Today's latest response asked for help or a call. The server stores that
    /// row even when nobody could be reached, so the home screen must not read it
    /// as "you're all set, your family has been notified". An I'm OK saved offline
    /// is newer than `lastCheckIn`, so it wins.
    var lastResponseWasUrgent: Bool {
        guard !checkInSavedOffline, let type = lastCheckIn?.responseType else { return false }
        return type != .ok
    }

    /// Undo is for an accidental I'm OK. The server undoes the newest response,
    /// so after a request for help it would delete the family's alert and pause
    /// escalation without telling them.
    var canUndo: Bool {
        undoableUntil != nil && !lastResponseWasUrgent
    }

    /// Coalesce reload triggers. `loadStatus` is invoked from `.task`,
    /// `scenePhase == .active`, AND the `didSyncCheckIns` observer — and
    /// `loadStatus` itself calls `syncPendingCheckIns()`, which on success posts
    /// `didSyncCheckIns`. Without coalescing, that re-enters `loadStatus` for a
    /// full extra round of queries. Re-entrant callers await the in-flight load.
    func loadStatus() async {
        if let loadTask {
            return await loadTask.value
        }
        // Clear the handle from inside the task (via the trailing assignment)
        // rather than after `await task.value`: the caller is usually a view's
        // `.task`, cancelled on disappear. If it's torn down at the suspension
        // below, a caller-side `loadTask = nil` would never run and every later
        // loadStatus() would return the cached completed task instantly — the
        // receiver's status would stop refreshing. The task clears itself.
        let task = Task { [weak self] in
            guard let self else { return }
            var answersBefore: Int
            repeat {
                answersBefore = self.answersGiven
                await self.performLoadStatus(answersBefore: answersBefore)
            } while answersBefore != self.answersGiven
            self.loadTask = nil
        }
        loadTask = task
        await task.value
    }

    private func performLoadStatus(answersBefore: Int) async {
        loadedReviewWeek = nil
        guard let family = try? await FamilyService.shared.getFamily() else {
            // Offline (or the lookup failed): keep the check-in button working.
            // Without a familyId, performCheckIn returned silently — the button
            // did nothing on every offline cold launch, defeating the queue.
            loadCachedStatus()
            return
        }
        familyId = family.id

        guard let session = try? await SupabaseService.shared.client.auth.session else { return }
        let receiverId = session.user.id
        Task { await refreshUrgentContact(receiverId: receiverId, familyId: family.id) }

        struct TimezoneOnly: Decodable { let timezone: String? }
        let tzRow: TimezoneOnly? = try? await SupabaseService.shared.client
            .from("users")
            .select("timezone")
            .eq("id", value: session.user.id.uuidString)
            .single()
            .execute()
            .value
        receiverTimezone = tzRow?.timezone

        // Sync any queued offline check-ins first so the subsequent status
        // query reflects them. Without this, a synced check-in would only
        // appear after the next manual refresh.
        await offlineService.syncPendingCheckIns()

        // Reset state BEFORE the query so a stale `true` from yesterday
        // doesn't bleed into today if the query returns nil. The `@StateObject`
        // persists across scene phases, so without this reset the receiver
        // sees "you're all set" indefinitely once they check in once.
        let todayCheckIn: CheckIn?
        do {
            todayCheckIn = try await CheckInService.shared.todayCheckInStatus(
                receiverId: session.user.id,
                familyId: family.id,
                timezone: tzRow?.timezone
            )
        } catch {
            // A failed query is not "not checked in". Treating it that way
            // flipped a receiver who had checked in back to "please check in".
            // Keep what we know and let the next load try again.
            Log.receiver.error("todayCheckInStatus failed: \(error.localizedDescription, privacy: .public)")
            isOffline = !offlineService.isOnline
            pendingOfflineCount = offlineService.pendingCount
            return
        }
        Log.receiver.debug("loadStatus tz=\(tzRow?.timezone ?? "nil", privacy: .public) hasCheckedInToday=\(todayCheckIn != nil, privacy: .public)")
        let requests = await recentRequests(receiverId: session.user.id, familyId: family.id)
        // They tapped while this was loading: loadStatus() starts over.
        guard answersBefore == answersGiven else { return }
        updateCheckedIn(
            today: todayCheckIn,
            queuedAt: offlineService.latestUnsyncedCheckInToday(familyId: family.id, receiverId: session.user.id),
            requests: requests
        )
        if hasCheckedInToday, requests != nil {
            // Answered here, on the widget, the watch or Siri: clear the
            // "please check in" banners still sitting on the Lock Screen. Not when
            // the requests couldn't be read: one may be for a later window.
            await ReceiverCheckInAftermath.removeDeliveredCheckInRequests()
        }
        // Keep the Undo affordance alive across reloads/foregrounds within the
        // grace window, derived from the server check-in time (offline-queued
        // rows are synced just above, so todayCheckIn reflects a real server row).
        if let checkedAt = todayCheckIn?.checkedInAt {
            let deadline = checkedAt.addingTimeInterval(Self.undoGraceSeconds)
            if deadline > Date() {
                if undoableUntil != deadline { openUndoWindow(deadline: deadline) }
            } else {
                undoableUntil = nil
            }
        } else {
            undoableUntil = nil
        }
        // A fresh load reflects server truth — clear any locally-picked mood so
        // the prompt reappears only if today's row genuinely has no mood yet.
        selectedMood = checkInSavedOffline ? nil : todayCheckIn?.mood

        await loadReceiverSettings(userId: session.user.id, familyId: family.id)

        // Load 30-day history for streak + consistency badges on the home header.
        // Failures here are non-fatal — the chips just stay hidden.
        if let history = try? await CheckInService.shared.checkInHistory(
            receiverId: session.user.id,
            familyId: family.id,
            days: 30
        ) {
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoTimestamps = history.map { isoFormatter.string(from: $0.checkedInAt) }
            // Use the receiver's configured timezone so the streak/consistency
            // chips bucket days the same way `todayCheckInStatus` does.
            let cal = Calendar.forTimezone(tzRow?.timezone)
            // A receiver with multiple windows/day must hit all of them for a
            // day to count toward the streak (US-IOS048). settings is loaded
            // above; default to 1/day if unavailable.
            let expectedPerDay = receiverSettings.map { Self.slotsCount(for: $0, calendar: cal) } ?? 1
            streakDays = Streaks.currentStreak(
                isoTimestamps: isoTimestamps, expectedPerDay: expectedPerDay, calendar: cal)
            consistencyPercent = Streaks.consistencyPercent(
                isoTimestamps: isoTimestamps, expectedPerDay: expectedPerDay, windowDays: 7, calendar: cal)
            let schedule = Streaks.scheduleConsistency(
                isoTimestamps: isoTimestamps, scheduledWeekdays: receiverSettings?.scheduledWeekdays, calendar: cal)
            loadedReviewWeek = ReviewWeek(
                streakDays: streakDays,
                scheduledDays: schedule.scheduledDays,
                checkedInDays: schedule.checkedInDays,
                askedForHelp: ReviewWeek.askedForHelp(in: history)
            )
        }

        // (Re)schedule or clear the local fallback reminder safety net.
        await refreshLocalFallbackReminder()

        isOffline = !offlineService.isOnline
        pendingOfflineCount = offlineService.pendingCount

        // Publish a snapshot to the shared App Group so Siri, Shortcuts, the
        // widget, the Control Center control, and the watch can check in and
        // show today's status without a live app session.
        await SharedCheckInPublisher.publish(
            familyId: family.id,
            isKidMode: receiverMode == .kid,
            hasCheckedInToday: hasCheckedInToday,
            lastCheckInAt: lastCheckIn?.checkedInAt,
            nextCheckInAt: nextCheckInTime,
            displayName: nil
        )
    }

    /// Offline fallback for `performLoadStatus`: the family and today's status
    /// from the snapshot this phone published on its last successful load.
    private func loadCachedStatus() {
        isOffline = !offlineService.isOnline
        pendingOfflineCount = offlineService.pendingCount
        guard let snapshot = SharedCheckInStore.load(),
              let cachedFamily = UUID(uuidString: snapshot.familyId),
              let cachedReceiver = UUID(uuidString: snapshot.receiverId) else { return }
        familyId = cachedFamily
        if urgentContact == nil { urgentContact = UrgentContactStore.load(for: cachedReceiver) }
        // Recomputed every time, never only set: this object outlives scene
        // phases, so an offline receiver who checked in yesterday must be
        // offered the button again after midnight.
        updateCheckedIn(
            today: lastCheckIn.flatMap { Calendar.current.isDateInToday($0.checkedInAt) ? $0 : nil },
            sharedAt: snapshot.isCheckedIn() ? snapshot.lastCheckInAt : nil,
            queuedAt: offlineService.latestUnsyncedCheckInToday(familyId: cachedFamily, receiverId: cachedReceiver),
            requests: nil
        )
        if nextCheckInTime == nil || (nextCheckInTime ?? .distantPast) < Date() {
            nextCheckInTime = snapshot.nextCheckInAt
        }
    }

    /// Decide between the "I'm OK" button and "you're all set", and whether to
    /// say the family is waiting.
    /// - Parameters:
    ///   - today: today's latest check-in on the server.
    ///   - sharedAt: today's check-in as the widget, Siri or the watch recorded it.
    ///   - queuedAt: today's latest check-in still waiting on this phone. It
    ///     counts: the receiver did tap, and the queue will deliver it.
    ///   - requests: nil when they could not be read, which keeps the open one known.
    func updateCheckedIn(today: CheckIn?, sharedAt: Date? = nil, queuedAt: Date?, requests: [CheckInRequest]?) {
        let prompt = CheckInPrompt(
            requests: requests ?? openRequest.map { [$0] } ?? [],
            answeredAt: [today?.checkedInAt, sharedAt, queuedAt].compactMap { $0 }.max()
        )
        lastCheckIn = today
        openRequest = prompt.openRequest
        hasCheckedInToday = prompt.isAnswered
        checkInSavedOffline = prompt.isAnswered
            && (queuedAt ?? .distantPast) > (today?.checkedInAt ?? .distantPast)
        if hasCheckedInToday { clearStaleMessages() }

        // A request the receiver just snoozed is still `pending` server-side
        // (escalation merely deferred), so don't re-surface the "family is
        // waiting" banner until the snooze window elapses. A missed window still
        // needs an answer, but there is nothing left to snooze.
        let pending = openRequest.flatMap { $0.status == .pending ? $0 : nil }
        let active = Self.isActivelyPending(pending)
        hasPendingRequest = active
        pendingRequestId = active ? pending?.id : nil
        // Receiver can snooze while a request is actively pending and the server
        // cap hasn't been hit (nil count = older backend = allow).
        canSnooze = active && (pending?.snoozeCount ?? 0) < Self.maxSnoozes
        if !active { snoozeConfirmation = nil }
    }

    /// A check-in has landed (here or elsewhere): an earlier failed tap's error
    /// and "Try Again", or a failed snooze's message, no longer apply.
    private func clearStaleMessages() {
        errorMessage = nil
        actionMessage = nil
    }

    /// The newest requests an "I'm OK" could answer; nil when they can't be read.
    private func recentRequests(receiverId: UUID, familyId: UUID) async -> [CheckInRequest]? {
        try? await SupabaseService.shared.client
            .from("checkin_requests")
            .select()
            .eq("receiver_id", value: receiverId.uuidString)
            .eq("family_id", value: familyId.uuidString)
            .in("status", values: ["pending", "missed"])
            .order("created_at", ascending: false)
            .limit(20)
            .execute()
            .value
    }

    /// Whether a fetched pending request should be surfaced as *actively*
    /// pending. A request whose `snoozedUntil` is still in the future was just
    /// snoozed and must not re-surface the pending banner. Pure for testability.
    nonisolated static func isActivelyPending(_ request: CheckInRequest?, now: Date = Date()) -> Bool {
        guard let request else { return false }
        if let until = request.snoozedUntil, until > now { return false }
        return true
    }

    /// Snooze the pending request: defer escalation server-side and re-arm the
    /// local fallback reminder for `snoozeMinutes` from now. Best-effort — if the
    /// network call fails, the local reminder still fires and the server
    /// escalation proceeds normally (snooze is a deferral, not a guarantee).
    func snoozePendingRequest() async {
        guard let requestId = pendingRequestId, !isSnoozing else { return }
        isSnoozing = true
        snoozeConfirmation = nil
        actionMessage = nil
        defer { isSnoozing = false }

        do {
            let updated = try await CheckInService.shared.snoozeCheckIn(
                requestId: requestId, minutes: Self.snoozeMinutes
            )
            openRequest = updated
            canSnooze = (updated.snoozeCount ?? Self.maxSnoozes) < Self.maxSnoozes
            snoozeConfirmation = "Snoozed for \(Self.snoozeMinutes) minutes."
            await PushNotificationService.shared.scheduleLocalCheckinFallback(
                at: Date().addingTimeInterval(TimeInterval(Self.snoozeMinutes * 60)),
                isKidMode: receiverMode == .kid
            )
            await AnalyticsService.shared.track(.checkInSnoozed)
        } catch {
            // Surface the most useful message (e.g. snooze limit reached) but
            // still defer the local reminder so the receiver isn't nagged early.
            actionMessage = (error as NSError).localizedDescription
            await PushNotificationService.shared.scheduleLocalCheckinFallback(
                at: Date().addingTimeInterval(TimeInterval(Self.snoozeMinutes * 60)),
                isKidMode: receiverMode == .kid
            )
        }
    }

    /// Schedule a one-shot local reminder as a safety net against a missed
    /// server push, or cancel it if the receiver has already checked in.
    private func refreshLocalFallbackReminder() async {
        guard !hasCheckedInToday, let settings = receiverSettings, !settings.schedulePaused,
              let fallbackDate = nextFallbackDate(from: settings) else {
            await PushNotificationService.shared.cancelLocalCheckinFallback()
            return
        }
        await PushNotificationService.shared.scheduleLocalCheckinFallback(
            at: fallbackDate,
            isKidMode: receiverMode == .kid
        )
    }

    /// Next moment a check-in is expected (today if still upcoming, else
    /// tomorrow), pushed out by the grace period so the local fallback fires
    /// only after the server push has had its chance.
    private func nextFallbackDate(from settings: ReceiverSettings) -> Date? {
        // Honor the full schedule (weekday/weekend/custom/paused/quiet-hours),
        // then push out by the grace period so the local fallback fires only
        // after the server push has had its chance.
        let cal = Calendar.forTimezone(receiverTimezone)
        guard let target = Self.nextScheduledCheckIn(for: settings, calendar: cal) else { return nil }
        return cal.date(byAdding: .minute, value: settings.gracePeriodMinutes, to: target)
    }

    /// Parse a stored "HH:mm[:ss]" check-in time into hour/minute components.
    nonisolated static func parseCheckinTime(_ raw: String) -> (hour: Int, minute: Int)? {
        let parts = raw.split(separator: ":")
        guard parts.count >= 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return (hour, minute)
    }

    /// Resolve the next scheduled check-in moment, honoring the full schedule
    /// model: `scheduleType` (daily / weekday-weekend / custom), weekend and
    /// per-day custom times, `schedulePaused`, and quiet hours. Returns nil when
    /// paused or no day in the coming week has a scheduled time. Pure + testable.
    nonisolated static func nextScheduledCheckIn(
        for settings: ReceiverSettings,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Date? {
        guard !settings.schedulePaused else { return nil }

        // Scan today + a full week for the earliest scheduled slot after `now`.
        // A custom day may have multiple windows (US-IOS048), so consider every
        // time scheduled that day, in order.
        for dayOffset in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: now) else { continue }
            for timeString in scheduledTimes(for: settings, on: day, calendar: calendar) {
                guard let (hour, minute) = parseCheckinTime(timeString) else { continue }

                var comps = calendar.dateComponents([.year, .month, .day], from: day)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                guard let rawTarget = calendar.date(from: comps) else { continue }

                let target = deferPastQuietHours(rawTarget, settings: settings, calendar: calendar)
                if target > now { return target }
            }
        }
        return nil
    }

    /// The day-of-week key ("mon".."sun") for a date.
    nonisolated private static func dayKey(for day: Date, calendar: Calendar) -> String {
        switch calendar.component(.weekday, from: day) {
        case 1: return "sun"
        case 2: return "mon"
        case 3: return "tue"
        case 4: return "wed"
        case 5: return "thu"
        case 6: return "fri"
        case 7: return "sat"
        default: return "mon"
        }
    }

    /// All "HH:mm" times scheduled for the given day, sorted ascending. Empty if
    /// no check-in is scheduled that day. For daily/weekday-weekend schedules
    /// this is a single time; custom schedules may return several (US-IOS048).
    nonisolated static func scheduledTimes(
        for settings: ReceiverSettings,
        on day: Date,
        calendar: Calendar
    ) -> [String] {
        let weekday = calendar.component(.weekday, from: day) // 1 = Sun ... 7 = Sat
        let isWeekend = (weekday == 1 || weekday == 7)

        switch settings.scheduleType {
        case .daily:
            return [settings.checkinTime]
        case .weekdayWeekend:
            return [isWeekend ? (settings.weekendCheckinTime ?? settings.checkinTime) : settings.checkinTime]
        case .custom:
            guard let custom = settings.customSchedule else { return [settings.checkinTime] }
            return custom.times(forDayKey: dayKey(for: day, calendar: calendar))
        }
    }

    /// Number of check-in windows scheduled for `day` — the "expected per day"
    /// count used by streak/consistency math (US-IOS048).
    nonisolated static func slotsCount(
        for settings: ReceiverSettings,
        on day: Date = Date(),
        calendar: Calendar = .current
    ) -> Int {
        max(1, scheduledTimes(for: settings, on: day, calendar: calendar).count)
    }

    /// The slot key to attach to a check-in happening at `now`. Returns nil when
    /// the day has at most one window (legacy day-level dedup is preserved).
    /// Otherwise returns the "HH:mm" of the window this check-in is responding
    /// to — the scheduled time closest to `now` — so multiple windows in a day
    /// stay distinct server-side.
    nonisolated static func currentSlotKey(
        for settings: ReceiverSettings,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        let times = scheduledTimes(for: settings, on: now, calendar: calendar)
        guard times.count > 1 else { return nil }

        let nowMinutes = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        var best: (time: String, distance: Int)?
        for time in times {
            guard let (h, m) = parseCheckinTime(time) else { continue }
            let distance = abs(h * 60 + m - nowMinutes)
            if best == nil || distance < best!.distance {
                best = (time, distance)
            }
        }
        return best?.time
    }

    /// The window an answer given now is for. An open request from today names it,
    /// as when answering from the notification: the closest window could be the
    /// next one, and the server would then never ask for that one.
    nonisolated static func answeredSlotKey(
        settings: ReceiverSettings?,
        openRequest: CheckInRequest?,
        now: Date = Date()
    ) -> String? {
        let calendar = Calendar.forTimezone(settings?.timezone)
        if let openRequest, let slotKey = openRequest.slotKey,
           calendar.isDate(openRequest.createdAt, inSameDayAs: now) {
            return slotKey
        }
        return settings.flatMap { currentSlotKey(for: $0, now: now, calendar: calendar) }
    }

    /// If `date` falls inside the receiver's quiet hours, defer it to the end of
    /// quiet hours so a reminder isn't scheduled during a do-not-disturb window.
    nonisolated private static func deferPastQuietHours(
        _ date: Date,
        settings: ReceiverSettings,
        calendar: Calendar
    ) -> Date {
        guard let qStart = settings.quietHoursStart, let qEnd = settings.quietHoursEnd,
              let (sh, sm) = parseCheckinTime(qStart), let (eh, em) = parseCheckinTime(qEnd) else {
            return date
        }
        let minutesOfDay = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        let startMin = sh * 60 + sm
        let endMin = eh * 60 + em

        let inQuiet: Bool
        if startMin <= endMin {
            inQuiet = minutesOfDay >= startMin && minutesOfDay < endMin
        } else {
            // Window wraps midnight (e.g. 22:00–07:00).
            inQuiet = minutesOfDay >= startMin || minutesOfDay < endMin
        }
        guard inQuiet else { return date }

        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        comps.hour = eh
        comps.minute = em
        comps.second = 0
        var endDate = calendar.date(from: comps) ?? date
        if endDate <= date {
            endDate = calendar.date(byAdding: .day, value: 1, to: endDate) ?? endDate
        }
        return endDate
    }

    private func loadReceiverSettings(userId: UUID, familyId: UUID) async {
        do {
            let members: [FamilyMember] = try await SupabaseService.shared.client
                .from("family_members")
                .select()
                .eq("user_id", value: userId.uuidString)
                .eq("family_id", value: familyId.uuidString)
                .limit(1)
                .execute()
                .value

            guard let member = members.first else { return }
            receiverMemberId = member.id

            let settings: ReceiverSettings = try await SupabaseService.shared.client
                .from("receiver_settings")
                .select()
                .eq("family_member_id", value: member.id.uuidString)
                .single()
                .execute()
                .value

            receiverSettings = settings
            receiverMode = settings.receiverMode
            simpleMode = settings.simpleMode
            audioConfirmationEnabled = settings.audioConfirmationEnabled
            computeNextCheckInTime(from: settings)
        } catch {
            // Non-critical — default to standard mode
        }
    }

    /// Receiver self-service: toggle Simple Mode from their own device.
    /// Applied optimistically; rolled back with a plain-language message if
    /// the save fails, so the next reload doesn't silently flip it back.
    @discardableResult
    func updateSimpleMode(_ value: Bool) async -> Bool {
        let previous = simpleMode
        simpleMode = value
        let saved = await updateReceiverSetting(["simple_mode": String(value)])
        if !saved {
            simpleMode = previous
            actionMessage = value
                ? String(localized: "Couldn't turn on Simple Mode. Please check your connection and try again.")
                : String(localized: "Couldn't turn off Simple Mode. Please check your connection and try again.")
        }
        return saved
    }

    /// Receiver self-service: toggle spoken/audible confirmation. Rolled back
    /// with a message on failure, like `updateSimpleMode`.
    @discardableResult
    func updateAudioConfirmation(_ value: Bool) async -> Bool {
        let previous = audioConfirmationEnabled
        audioConfirmationEnabled = value
        let saved = await updateReceiverSetting(["audio_confirmation_enabled": String(value)])
        if !saved {
            audioConfirmationEnabled = previous
            actionMessage = value
                ? String(localized: "Couldn't turn on Spoken Confirmation. Please check your connection and try again.")
                : String(localized: "Couldn't turn off Spoken Confirmation. Please check your connection and try again.")
        }
        return saved
    }

    /// Writes the receiver's own settings row. Returns false when the row is
    /// unknown (settings never loaded) or the server rejects the update.
    private func updateReceiverSetting(_ updates: [String: String]) async -> Bool {
        guard let memberId = receiverMemberId else {
            Log.settings.error("Receiver setting not saved: family member id not loaded")
            return false
        }
        do {
            try await SupabaseService.shared.client
                .from("receiver_settings")
                .update(updates)
                .eq("family_member_id", value: memberId.uuidString)
                .execute()
            actionMessage = nil
            DailyOKHaptics.success()
            return true
        } catch {
            Log.settings.error("Failed to update receiver setting: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func computeNextCheckInTime(from settings: ReceiverSettings) {
        // Use the full schedule resolver so the displayed "next check-in" matches
        // the receiver's weekday/weekend/custom schedule (and is nil when paused).
        // Bucket in the receiver's account timezone, not the device zone.
        nextCheckInTime = Self.nextScheduledCheckIn(
            for: settings,
            calendar: Calendar.forTimezone(receiverTimezone)
        )
    }

    func performCheckIn() async {
        guard let familyId, !isCheckingIn else { return }

        isCheckingIn = true
        errorMessage = nil

        // Tag the check-in with the window it satisfies so a receiver with
        // multiple windows/day (US-IOS048) doesn't collapse to one row. nil for
        // single-window receivers preserves legacy one-per-day dedup.
        let slotKey = Self.answeredSlotKey(settings: receiverSettings, openRequest: openRequest)

        do {
            let checkIn = try await offlineService.performCheckIn(
                familyId: familyId,
                mood: nil,
                source: .app,
                slotKey: slotKey
            )

            answersGiven += 1
            hasCheckedInToday = true
            hasPendingRequest = false
            selectedMood = nil
            actionMessage = nil
            if let checkIn {
                lastCheckIn = checkIn
                openRequest = nil
                checkInSavedOffline = false
                // They are OK now: stop showing an earlier request as unsent,
                // unless the server answered with that request's own row.
                if case .notSent = urgentState, !lastResponseWasUrgent { urgentState = .idle }
                // Open the undo grace window for an accidental tap — only for a
                // check-in the server has; a queued one has no row to undo.
                startUndoWindow(checkedInAt: checkIn.checkedInAt)
                Task { await AnalyticsService.shared.track(.checkIn) }
            } else {
                // Offline: saved on the phone, sent when back online. Not an
                // error, not "family notified", and nothing to undo yet.
                markSavedOffline()
            }
            await ReceiverCheckInAftermath.record(at: checkIn?.checkedInAt ?? Date())
        } catch is NetworkError {
            // The request failed for lack of connectivity and was queued.
            answersGiven += 1
            hasCheckedInToday = true
            hasPendingRequest = false
            markSavedOffline()
            await ReceiverCheckInAftermath.record(at: Date())
        } catch {
            // Real failure (auth, server 5xx, etc): do NOT flip the UI to
            // "checked in" — otherwise the receiver sees "you're all set"
            // for a check-in that was never recorded.
            errorMessage = error.localizedDescription
        }

        isCheckingIn = false
    }

    // MARK: - App Store rating

    /// Today's check-in is made and can't be undone any more, and nobody is waiting
    /// for another one.
    var isCheckInFinished: Bool {
        hasCheckedInToday && !isCheckingIn && !isUndoing && undoableUntil == nil
            && !hasPendingRequest && openRequest == nil
    }

    func isGoodReviewMoment(for audience: ReviewAudience) -> Bool {
        guard errorMessage == nil, actionMessage == nil, urgentState == .idle,
              !isOffline, !checkInSavedOffline, var week = loadedReviewWeek else { return false }
        week.checkInUnfinished = !isCheckInFinished
        return ReviewPromptService.shared.isGoodMoment(for: audience, weeks: [week])
    }

    /// Looks once more, now at the whole week's requests. False when they can't be read.
    func confirmReviewMoment(for audience: ReviewAudience) async -> Bool {
        guard isGoodReviewMoment(for: audience), let familyId else { return false }
        guard let missed = try? await ReviewEvidence.missedThisWeek(familyId: familyId), !missed else { return false }
        return isGoodReviewMoment(for: audience)
    }

    // MARK: - I need help / Call me

    /// Ask the family for help or a call, whether or not today's check-in is
    /// done. Ends in `.sent` only when the server says someone was told;
    /// everything else is `.notSent`, and nothing is queued for later.
    func sendUrgentRequest(_ kind: UrgentRequestKind) async {
        if case .sending = urgentState { return }
        urgentState = .sending(kind)
        let deps = urgentDependencies ?? .live

        do {
            var knownFamilyId = familyId
            if knownFamilyId == nil { knownFamilyId = try await deps.resolveFamilyId() }
            guard let target = knownFamilyId else {
                urgentState = .notSent(kind, deps.isOnline() ? .failed : .offline)
                return
            }
            let slotKey = Self.answeredSlotKey(settings: receiverSettings, openRequest: openRequest)
            let result = try await deps.send(target, kind, slotKey)

            guard result.alerted == true else {
                urgentState = .notSent(kind, result.alerted == false ? .nobodyReached : .unconfirmed)
                return
            }
            urgentState = .sent(kind)
            urgentSentAt = Date()
            hasPendingRequest = false
            answersGiven += 1
            openRequest = nil
            if let checkIn = result.checkIn {
                lastCheckIn = checkIn
                hasCheckedInToday = true
                checkInSavedOffline = false
                selectedMood = nil
                clearStaleMessages()
            }
            await deps.recordSent()
        } catch {
            Log.receiver.error("Urgent request not sent: \(error.localizedDescription, privacy: .public)")
            urgentState = .notSent(kind, UrgentRequestFailure(error: error, isOnline: deps.isOnline()))
        }
    }

    /// Back to the choices. Ignored mid-send, so a request in flight always
    /// reports how it ended.
    func resetUrgentRequest() {
        if case .sending = urgentState { return }
        urgentState = .idle
    }

    /// Drop a "sent" result that no longer answers what the receiver is asking
    /// now, so an earlier request is never mistaken for a new one. Results that
    /// were not sent stay.
    func clearSentRequest(olderThan age: TimeInterval = 0, now: Date = Date()) {
        guard case .sent = urgentState else { return }
        if let urgentSentAt, now.timeIntervalSince(urgentSentAt) < age { return }
        urgentState = .idle
    }

    /// Keep a number to call, saved on the phone for when there is no data.
    private func refreshUrgentContact(receiverId: UUID, familyId: UUID) async {
        if urgentContact == nil { urgentContact = UrgentContactStore.load(for: receiverId) }
        // A failed lookup keeps the saved number.
        guard let members = try? await FamilyService.shared.getFamilyMembers(familyId: familyId) else { return }
        let contact = UrgentContact.choose(from: members, excluding: receiverId)
        urgentContact = contact
        if let contact {
            UrgentContactStore.save(contact, for: receiverId)
        } else {
            UrgentContactStore.remove(for: receiverId)
        }
    }

    private func markSavedOffline() {
        checkInSavedOffline = true
        isOffline = true
        undoableUntil = nil
        pendingOfflineCount = offlineService.pendingCount
        Task { await AnalyticsService.shared.track(.checkInOffline) }
    }

    /// Open the post-check-in undo window and auto-close it when the grace
    /// period lapses so the button can't linger past the server-side limit.
    /// The server may answer with an earlier check-in of the day, which it would
    /// refuse to undo by now.
    private func startUndoWindow(checkedInAt: Date) {
        let deadline = checkedInAt.addingTimeInterval(Self.undoGraceSeconds)
        if deadline > Date() {
            openUndoWindow(deadline: deadline)
        } else {
            undoableUntil = nil
        }
    }

    /// Open (or re-open) the undo window to a specific deadline and schedule it to
    /// auto-close. Used both right after a check-in and when a reload finds the
    /// grace window still open, so the Undo button survives backgrounding.
    private func openUndoWindow(deadline: Date) {
        undoableUntil = deadline
        Task { [weak self] in
            let interval = deadline.timeIntervalSinceNow
            if interval > 0 { try? await Task.sleep(for: .seconds(interval)) }
            guard let self else { return }
            // Only clear if it's still the same window we opened (a later
            // check-in may have re-opened it).
            if self.undoableUntil == deadline { self.undoableUntil = nil }
        }
    }

    /// Undo the just-recorded check-in (US-IOS048). Reverses the server row,
    /// re-opens any requests it closed, and returns the UI to the pre-check-in
    /// state. No-op once the grace window has lapsed.
    func undoCheckIn() async {
        guard canUndo, let familyId, let until = undoableUntil, until > Date(), !isUndoing else { return }
        isUndoing = true
        defer { isUndoing = false }
        do {
            try await CheckInService.shared.undoLastCheckIn(familyId: familyId)
            // Roll the UI back to "not yet checked in".
            answersGiven += 1
            hasCheckedInToday = false
            lastCheckIn = nil
            selectedMood = nil
            undoableUntil = nil
            // Not `clear()`: that also wiped the shared session tokens and
            // signed the widget, Siri and the watch out.
            SharedCheckInPublisher.markNotCheckedIn()
            // Re-evaluate the pending request and fallback reminder, since the
            // server may have re-opened a request the undo restored.
            await loadStatus()
            DailyOKHaptics.warning()
            Task { await AnalyticsService.shared.track(.checkInUndone) }
        } catch {
            actionMessage = DailyOKError.network(error).localizedDescription
        }
    }

    /// Attach an optional mood to today's check-in row after the fact. Updates
    /// the UI optimistically; on failure the selection is rolled back (so the
    /// picker reappears) and a message says so — the check-in itself stands.
    @discardableResult
    func setMood(_ mood: Mood) async -> Bool {
        let previous = selectedMood
        selectedMood = mood
        guard let checkIn = lastCheckIn else {
            selectedMood = previous
            actionMessage = String(localized: "Couldn't save how you're feeling. Your check-in was still sent.")
            return false
        }
        do {
            try await SupabaseService.shared.client
                .from("checkins")
                .update(["mood": mood.rawValue])
                .eq("id", value: checkIn.id.uuidString)
                .execute()
            actionMessage = nil
            await AnalyticsService.shared.track(.moodSubmitted, properties: ["mood": mood.rawValue])
            return true
        } catch {
            Log.receiver.error("Failed to save mood: \(error.localizedDescription, privacy: .public)")
            selectedMood = previous
            actionMessage = String(localized: "Couldn't save how you're feeling. Please try again — your check-in was still sent.")
            return false
        }
    }
}
