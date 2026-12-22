package net.dailyok.android.viewmodels

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.auth
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import net.dailyok.android.data.models.CheckIn
import net.dailyok.android.data.models.CheckInRequest
import net.dailyok.android.data.models.CheckInResponseType
import net.dailyok.android.data.models.UrgentContact
import net.dailyok.android.data.models.UrgentFailure
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.data.models.DaySchedule
import net.dailyok.android.data.models.FamilyMember
import net.dailyok.android.data.models.Mood
import net.dailyok.android.data.models.ReceiverSettings
import net.dailyok.android.data.models.ScheduleType
import java.time.DayOfWeek
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.format.TextStyle
import java.util.Locale
import net.dailyok.android.network.DailyOKError
import net.dailyok.android.services.AnalyticsService
import net.dailyok.android.services.BackgroundReporting
import net.dailyok.android.services.CheckInService
import net.dailyok.android.services.OfflineCheckInService
import net.dailyok.android.services.UrgentContacts
import net.dailyok.android.util.CheckInSlots
import androidx.compose.runtime.Immutable
import javax.inject.Inject

@Immutable
data class ReceiverUiState(
    val hasCheckedInToday: Boolean = false,
    /** Today's check-in is only on this phone; the family has not been told. */
    val checkInSavedOffline: Boolean = false,
    val isCheckingIn: Boolean = false,
    val lastCheckIn: CheckIn? = null,
    val errorMessage: String? = null,
    val nextCheckInTime: String? = null,
    val receiverName: String = "",
    val pendingRequestId: String? = null,
    val familyId: String? = null,
    val receiverId: String? = null,
    val isLoading: Boolean = true,
    val selectedMood: Mood? = null,
    val showMoodSelector: Boolean = false,
    val isKidMode: Boolean = false,
    val selectedLocationLabel: String? = null,
    val selectedKidResponse: String? = null,
    val showLocationSelector: Boolean = false,
    val showKidResponseButtons: Boolean = false,
    val streakDays: Int = 0,
    val consistencyPercent: Int = 0,
    val urgent: UrgentState = UrgentState.Idle,
    /** Who to phone when a request does not get through. */
    val urgentContact: UrgentContact? = null
) {
    /**
     * Today's latest response, when it asked for help or a call. The server keeps
     * that row even when nobody could be reached, so it must not read as "all set".
     */
    val urgentResponse: CheckInResponseType?
        get() = lastCheckIn?.responseType?.takeIf { it != CheckInResponseType.Ok && !checkInSavedOffline }
}

@HiltViewModel
class ReceiverViewModel @Inject constructor(
    private val supabase: SupabaseClient,
    private val checkInService: CheckInService,
    private val offlineCheckInService: OfflineCheckInService,
    private val analyticsService: AnalyticsService,
    private val backgroundReporting: BackgroundReporting,
    private val urgentContacts: UrgentContacts
) : ViewModel() {

    val isOffline: StateFlow<Boolean> = offlineCheckInService.isOffline
    val pendingOfflineCount: StateFlow<Int> = offlineCheckInService.pendingOfflineCount

    private val _uiState = MutableStateFlow(ReceiverUiState())
    val uiState: StateFlow<ReceiverUiState> = _uiState.asStateFlow()

    /** Null until loaded; decides which window an "I'm OK" answers. */
    private var settings: ReceiverSettings? = null

    /** What an "I'm OK" would answer, as last read. */
    private var openRequest: CheckInRequest? = null

    private var loadJob: Job? = null

    /** Counts answers given here, so a load that started before one can't undo it on screen. */
    private var answersGiven = 0

    init {
        loadReceiverState()
        viewModelScope.launch {
            // The queue emptied while the screen said "saved on this phone":
            // show what the server has.
            pendingOfflineCount.collect { count ->
                if (count == 0 && _uiState.value.checkInSavedOffline) loadReceiverState()
            }
        }
    }

    /**
     * The screen is in front again. The app can stay open for days, so without
     * this it still says "You're all set!" when the next window comes round.
     */
    fun refresh() {
        clearSentRequest(olderThanMs = SENT_SHOWN_MS)
        if (loadJob?.isActive == true) return
        val state = _uiState.value
        loadReceiverState(quiet = state.familyId != null && state.errorMessage == null)
    }

    /** [quiet] keeps what is on screen while loading and when loading fails. */
    private fun loadReceiverState(quiet: Boolean = false) {
        loadJob = viewModelScope.launch {
            if (!quiet) _uiState.value = _uiState.value.copy(isLoading = true, errorMessage = null)
            val answersBefore = answersGiven
            try {
                // Loads the stored session first: coming back from the
                // background it may not be in memory yet.
                val userId = checkInService.currentUserId()
                if (userId == null) {
                    if (quiet) expireYesterday()
                    return@launch
                }

                if (_uiState.value.urgentContact == null) {
                    _uiState.value = _uiState.value.copy(urgentContact = urgentContacts.saved(userId))
                }

                val member = supabase.postgrest.from("family_members")
                    .select {
                        filter { eq("user_id", userId) }
                        filter { eq("role", "receiver") }
                        filter { eq("status", "active") }
                    }
                    .decodeSingleOrNull<FamilyMember>()

                if (member == null) {
                    _uiState.value = _uiState.value.copy(
                        isLoading = false,
                        errorMessage = "No family membership found."
                    )
                    return@launch
                }

                // All a request for help needs, so it does not wait for the rest.
                _uiState.value = _uiState.value.copy(familyId = member.familyId, receiverId = userId)
                viewModelScope.launch {
                    val contact = urgentContacts.refresh(member.familyId, userId)
                    _uiState.value = _uiState.value.copy(urgentContact = contact)
                }

                val settings = supabase.postgrest.from("receiver_settings")
                    .select {
                        filter { eq("family_member_id", member.id) }
                    }
                    .decodeSingleOrNull<ReceiverSettings>()

                this@ReceiverViewModel.settings = settings
                backgroundReporting.onReceiverSettings(
                    familyId = member.familyId,
                    locationTrackingEnabled = settings?.locationTrackingEnabled == true
                )

                // Anything still queued goes first, so the status below includes it.
                try {
                    offlineCheckInService.syncPendingCheckIns()
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (_: Exception) {
                }

                // "Today" is the receiver's local day, not the device's, so a
                // user who travelled to a different timezone (or mistakenly
                // has a device TZ that disagrees with their profile) still
                // sees the correct state.
                val todayCheckIn = checkInService.todayCheckInStatus(
                    userId,
                    member.familyId,
                    settings?.timezone
                )
                android.util.Log.d(
                    "ReceiverViewModel",
                    "loadReceiverState: tz=${settings?.timezone} todayCheckIn=${todayCheckIn?.checkedInAt}"
                )

                val savedOffline = todayCheckIn == null && try {
                    offlineCheckInService.hasQueuedToday(member.familyId, userId)
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (_: Exception) {
                    false
                }

                // Asked for after the last answer: a later window, or the family
                // checking in again. Either still needs an "I'm OK".
                val openRequest = checkInService.latestOpenRequest(userId, member.familyId, settings?.timezone)
                    ?.takeIf { todayCheckIn == null || isAfter(it.createdAt, todayCheckIn.checkedInAt) }
                val answered = todayCheckIn != null && openRequest == null

                // Streak + 7-day consistency from the receiver's own 30-day
                // history. Failures are non-fatal — chips just stay hidden.
                val (streakDays, consistencyPercent) = try {
                    val history = checkInService.checkInHistory(userId, member.familyId, 30)
                    val timestamps = history.map { it.checkedInAt }
                    net.dailyok.android.util.Streaks.currentStreak(timestamps) to
                        net.dailyok.android.util.Streaks.consistencyPercent(timestamps, windowDays = 7)
                } catch (_: Exception) {
                    0 to 0
                }

                if (answersGiven != answersBefore) {
                    _uiState.value = _uiState.value.copy(isLoading = false)
                    return@launch
                }

                if (!answered) forgetLastAnswer()
                this@ReceiverViewModel.openRequest = openRequest
                _uiState.value = _uiState.value.copy(
                    isLoading = false,
                    familyId = member.familyId,
                    receiverId = userId,
                    hasCheckedInToday = answered || savedOffline,
                    checkInSavedOffline = savedOffline,
                    lastCheckIn = todayCheckIn,
                    pendingRequestId = openRequest?.id,
                    nextCheckInTime = computeNextCheckInTime(settings),
                    receiverName = member.user?.displayName ?: "",
                    isKidMode = settings?.receiverMode == net.dailyok.android.data.models.ReceiverMode.Kid,
                    streakDays = streakDays,
                    consistencyPercent = consistencyPercent
                )
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                if (quiet) {
                    if (answersGiven == answersBefore) expireYesterday()
                    return@launch
                }
                _uiState.value = _uiState.value.copy(
                    isLoading = false,
                    errorMessage = e.message ?: "Failed to load check-in status."
                )
            }
        }
    }

    /** With no answer from the server, yesterday's check-in still must not count for today. */
    private suspend fun expireYesterday() {
        val state = _uiState.value
        val familyId = state.familyId ?: return
        val receiverId = state.receiverId ?: return
        if (!state.hasCheckedInToday || state.lastCheckIn?.let {
                checkInService.isWithinLocalToday(it.checkedInAt, settings?.timezone)
            } == true) return
        val queued = try {
            offlineCheckInService.hasQueuedToday(familyId, receiverId)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        }
        if (queued) return
        forgetLastAnswer()
        _uiState.value = _uiState.value.copy(
            hasCheckedInToday = false,
            checkInSavedOffline = false,
            lastCheckIn = null,
            pendingRequestId = null
        )
    }

    /** The follow-up questions belong to the answer they came after. */
    private fun forgetLastAnswer() {
        _uiState.value = _uiState.value.copy(
            showMoodSelector = false,
            showLocationSelector = false,
            showKidResponseButtons = false,
            selectedMood = null,
            selectedLocationLabel = null,
            selectedKidResponse = null
        )
    }

    /** False when either time can't be read, which leaves the check-in standing. */
    private fun isAfter(time: String, other: String): Boolean = try {
        java.time.OffsetDateTime.parse(time).isAfter(java.time.OffsetDateTime.parse(other))
    } catch (_: Exception) {
        false
    }

    fun checkIn() {
        val state = _uiState.value
        val familyId = state.familyId ?: return
        val receiverId = state.receiverId ?: return
        // `requestId` is optional — when the user taps "I'm OK" outside of a
        // scheduled/on-demand notification there's no pending request row, so
        // the edge function records the check-in via receiver_id+family_id.
        val requestId = state.pendingRequestId
        answersGiven++

        viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isCheckingIn = true, errorMessage = null)
            try {
                val sent = offlineCheckInService.performCheckIn(
                    familyId = familyId,
                    receiverId = receiverId,
                    requestId = requestId,
                    mood = state.selectedMood?.name?.lowercase(),
                    source = "app",
                    slotKey = answeredSlotKey()
                )

                openRequest = null
                analyticsService.track(AnalyticsService.CHECK_IN_COMPLETED)
                if (!sent) {
                    _uiState.value = _uiState.value.copy(
                        isCheckingIn = false,
                        hasCheckedInToday = true,
                        checkInSavedOffline = true,
                        lastCheckIn = null,
                        showMoodSelector = false
                    )
                    return@launch
                }

                // The check-in is recorded. Failing to read it back must not
                // tell the receiver it wasn't.
                val updatedCheckIn = try {
                    checkInService.todayCheckInStatus(receiverId, familyId, settings?.timezone)
                } catch (_: DailyOKError) {
                    null
                }

                _uiState.value = _uiState.value.copy(
                    isCheckingIn = false,
                    hasCheckedInToday = true,
                    checkInSavedOffline = false,
                    lastCheckIn = updatedCheckIn,
                    pendingRequestId = null,
                    // Mood is written onto the row, so there has to be one.
                    showMoodSelector = updatedCheckIn != null &&
                        updatedCheckIn.responseType.let { it == null || it == CheckInResponseType.Ok },
                    // They are OK now: stop showing an earlier request as unsent.
                    urgent = _uiState.value.urgent.takeUnless { it is UrgentState.NotSent } ?: UrgentState.Idle
                )
            } catch (e: DailyOKError) {
                _uiState.value = _uiState.value.copy(
                    isCheckingIn = false,
                    errorMessage = e.localizedMessage
                )
            } catch (e: Exception) {
                _uiState.value = _uiState.value.copy(
                    isCheckingIn = false,
                    errorMessage = e.message ?: "Check-in failed."
                )
            }
        }
    }

    /**
     * The window an answer given now is for. An open request from today names it,
     * as when answering from the notification: the closest window could be the next
     * one, and the server would then never ask for that one.
     */
    private fun answeredSlotKey(): String? =
        openRequest?.takeIf { checkInService.isWithinLocalToday(it.createdAt, settings?.timezone) }?.slotKey
            ?: currentSlotKey()

    /** In the schedule's zone, because that is where the server's window times are. */
    private fun currentSlotKey(): String? {
        val settings = settings ?: return null
        val zone = try {
            ZoneId.of(settings.timezone)
        } catch (_: Exception) {
            ZoneId.systemDefault()
        }
        return CheckInSlots.currentSlotKey(settings, java.time.ZonedDateTime.now(zone))
    }

    fun selectMood(mood: Mood) {
        _uiState.value = _uiState.value.copy(selectedMood = mood)
    }

    fun submitMood() {
        val mood = _uiState.value.selectedMood ?: return
        val checkIn = _uiState.value.lastCheckIn ?: return

        viewModelScope.launch {
            try {
                supabase.postgrest.from("checkins")
                    .update(kotlinx.serialization.json.buildJsonObject {
                        put("mood", kotlinx.serialization.json.JsonPrimitive(mood.name.lowercase()))
                    }) {
                        filter { eq("id", checkIn.id) }
                    }
                analyticsService.track(AnalyticsService.MOOD_SUBMITTED, mapOf("mood" to mood.name))
                _uiState.value = _uiState.value.copy(
                    showMoodSelector = false,
                    lastCheckIn = checkIn.copy(mood = mood),
                    showLocationSelector = _uiState.value.isKidMode,
                    showKidResponseButtons = false
                )
            } catch (_: Exception) {
                _uiState.value = _uiState.value.copy(
                    showMoodSelector = false,
                    showLocationSelector = _uiState.value.isKidMode
                )
            }
        }
    }

    fun skipMood() {
        _uiState.value = _uiState.value.copy(
            showMoodSelector = false,
            showLocationSelector = _uiState.value.isKidMode
        )
    }

    fun selectLocationLabel(label: String) {
        _uiState.value = _uiState.value.copy(selectedLocationLabel = label)
    }

    fun submitLocationLabel() {
        val label = _uiState.value.selectedLocationLabel ?: return
        val checkIn = _uiState.value.lastCheckIn ?: return

        viewModelScope.launch {
            try {
                supabase.postgrest.from("checkins")
                    .update(kotlinx.serialization.json.buildJsonObject {
                        put("location_label", kotlinx.serialization.json.JsonPrimitive(label))
                    }) {
                        filter { eq("id", checkIn.id) }
                    }
                _uiState.value = _uiState.value.copy(
                    showLocationSelector = false,
                    showKidResponseButtons = true,
                    lastCheckIn = checkIn.copy(locationLabel = label)
                )
            } catch (_: Exception) {
                _uiState.value = _uiState.value.copy(
                    showLocationSelector = false,
                    showKidResponseButtons = true
                )
            }
        }
    }

    fun skipLocationLabel() {
        _uiState.value = _uiState.value.copy(
            showLocationSelector = false,
            showKidResponseButtons = true
        )
    }

    fun selectKidResponse(response: String) {
        _uiState.value = _uiState.value.copy(selectedKidResponse = response)
    }

    fun submitKidResponse() {
        val response = _uiState.value.selectedKidResponse ?: return
        if (response == KID_SOS) {
            sendUrgentRequest(UrgentKind.NeedHelp, kidResponseType = KID_SOS)
            return
        }
        val checkIn = _uiState.value.lastCheckIn ?: return

        viewModelScope.launch {
            try {
                supabase.postgrest.from("checkins")
                    .update(kotlinx.serialization.json.buildJsonObject {
                        put("kid_response_type", kotlinx.serialization.json.JsonPrimitive(response))
                    }) {
                        filter { eq("id", checkIn.id) }
                    }
                _uiState.value = _uiState.value.copy(
                    showKidResponseButtons = false,
                    lastCheckIn = checkIn.copy(kidResponseType = response)
                )
            } catch (_: Exception) {
                _uiState.value = _uiState.value.copy(showKidResponseButtons = false)
            }
        }
    }

    /** What to repeat on "Try again". */
    private var urgentKidResponseType: String? = null

    /**
     * Ask the family for help or a call and report how it ended. Never queued: a
     * request that arrives hours later is not help. Works whether or not today's
     * check-in is done.
     */
    fun sendUrgentRequest(kind: UrgentKind, kidResponseType: String? = null) {
        if (_uiState.value.urgent is UrgentState.Sending) return
        urgentKidResponseType = kidResponseType
        val wasOnline = offlineCheckInService.hasNetworkConnectivity()
        _uiState.value = _uiState.value.copy(urgent = UrgentState.Sending(kind), showKidResponseButtons = false)

        viewModelScope.launch {
            val (familyId, receiverId) = whoIsAsking() ?: run {
                _uiState.value = _uiState.value.copy(
                    urgent = UrgentState.NotSent(kind, if (wasOnline) UrgentFailure.Failed else UrgentFailure.Offline)
                )
                return@launch
            }
            answersGiven++
            val cutLoadShort = loadJob?.isActive == true
            try {
                val result = checkInService.sendUrgentResponse(
                    kind = kind,
                    familyId = familyId,
                    receiverId = receiverId,
                    kidResponseType = kidResponseType,
                    slotKey = answeredSlotKey(),
                    // Android can be wrong about being offline, so still try once.
                    maxAttempts = if (wasOnline) 3 else 1
                )
                if (result.alerted == true) openRequest = null
                val current = _uiState.value.copy(urgent = UrgentState.from(kind, result.alerted))
                _uiState.value = if (result.alerted == true && result.checkIn != null) {
                    current.copy(
                        lastCheckIn = result.checkIn,
                        hasCheckedInToday = true,
                        checkInSavedOffline = false,
                        pendingRequestId = null,
                        showMoodSelector = false,
                        showLocationSelector = false
                    )
                } else current
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                _uiState.value = _uiState.value.copy(
                    urgent = UrgentState.NotSent(kind, UrgentFailure.from(e, wasOnline))
                )
            }
            if (_uiState.value.urgent is UrgentState.Sent) sentAtMs = System.currentTimeMillis()
            // The answer made that load stop early, so the rest of the screen is missing.
            if (cutLoadShort) {
                loadJob?.join()
                refresh()
            }
        }
    }

    /**
     * The family and receiver, waiting for them when someone asks for help before the
     * screen has loaded, and loading again when that failed.
     */
    private suspend fun whoIsAsking(): Pair<String, String>? {
        fun ids(state: ReceiverUiState) = state.familyId?.let { family -> state.receiverId?.let { family to it } }
        suspend fun idsFrom(load: Job?): Pair<String, String>? = coroutineScope {
            val known = async { uiState.first { ids(it) != null } }
            select {
                known.onAwait { ids(it) }
                load?.onJoin { ids(uiState.value) }
            }.also { known.cancel() }
        }
        ids(_uiState.value)?.let { return it }
        return withTimeoutOrNull(WHO_IS_ASKING_WAIT_MS) {
            loadJob?.takeIf { it.isActive }?.let { idsFrom(it) } ?: run {
                loadReceiverState()
                idsFrom(loadJob)
            }
        }
    }

    private var sentAtMs = 0L

    /**
     * Drop a "sent" result that no longer answers what is being asked now, so an
     * earlier request is never mistaken for a new one. Results that were not sent stay.
     */
    fun clearSentRequest(olderThanMs: Long = 0) {
        if (_uiState.value.urgent !is UrgentState.Sent) return
        if (System.currentTimeMillis() - sentAtMs < olderThanMs) return
        dismissUrgentResult()
    }

    fun retryUrgentRequest() {
        val failed = _uiState.value.urgent as? UrgentState.NotSent ?: return
        sendUrgentRequest(failed.kind, urgentKidResponseType)
    }

    /** Put the result away. Ignored mid-send, so a request always reports how it ended. */
    fun dismissUrgentResult() {
        if (_uiState.value.urgent is UrgentState.Sending) return
        _uiState.value = _uiState.value.copy(urgent = UrgentState.Idle, selectedKidResponse = null)
    }

    fun skipKidResponse() {
        _uiState.value = _uiState.value.copy(showKidResponseButtons = false)
    }

    fun retry() {
        loadReceiverState()
    }

    fun clearError() {
        _uiState.value = _uiState.value.copy(errorMessage = null)
    }

    private fun computeNextCheckInTime(settings: ReceiverSettings?): String? {
        if (settings == null) return null
        if (settings.schedulePaused) return "Notifications paused"

        val tz = try {
            ZoneId.of(settings.timezone)
        } catch (_: Exception) {
            ZoneId.systemDefault()
        }

        val now = java.time.ZonedDateTime.now(tz)
        val today = now.toLocalDate()

        return when (settings.scheduleType) {
            ScheduleType.Daily -> {
                val time = parseTime(settings.checkinTime)
                if (time != null && now.toLocalTime().isBefore(time)) {
                    formatTimeDisplay(time) + " today"
                } else {
                    formatTimeDisplay(time ?: LocalTime.of(9, 0)) + " tomorrow"
                }
            }
            ScheduleType.WeekdayWeekend -> {
                val isWeekend = today.dayOfWeek == DayOfWeek.SATURDAY || today.dayOfWeek == DayOfWeek.SUNDAY
                val timeStr = if (isWeekend) settings.weekendCheckinTime ?: settings.checkinTime else settings.checkinTime
                val time = parseTime(timeStr)
                if (time != null && now.toLocalTime().isBefore(time)) {
                    formatTimeDisplay(time) + " today"
                } else {
                    val tomorrow = today.plusDays(1)
                    val isTomorrowWeekend = tomorrow.dayOfWeek == DayOfWeek.SATURDAY || tomorrow.dayOfWeek == DayOfWeek.SUNDAY
                    val tomorrowTimeStr = if (isTomorrowWeekend) settings.weekendCheckinTime ?: settings.checkinTime else settings.checkinTime
                    formatTimeDisplay(parseTime(tomorrowTimeStr) ?: LocalTime.of(9, 0)) + " tomorrow"
                }
            }
            ScheduleType.Custom -> {
                val schedule = settings.customSchedule ?: return formatTimeDisplay(parseTime(settings.checkinTime) ?: LocalTime.of(9, 0))
                // Find next enabled day
                for (daysAhead in 0..7) {
                    val checkDate = today.plusDays(daysAhead.toLong())
                    val dayKey = checkDate.dayOfWeek.getDisplayName(TextStyle.SHORT, Locale.ENGLISH).lowercase().take(3)
                    val time = schedule.timesForDay(dayKey)
                        .mapNotNull(::parseTime)
                        .firstOrNull { daysAhead > 0 || now.toLocalTime().isBefore(it) }
                        ?: continue
                    if (daysAhead == 0) return formatTimeDisplay(time) + " today"
                    val dayName = checkDate.dayOfWeek.getDisplayName(TextStyle.FULL, Locale.ENGLISH)
                    return formatTimeDisplay(time) + " $dayName"
                }
                formatTimeDisplay(parseTime(settings.checkinTime) ?: LocalTime.of(9, 0))
            }
        }
    }

    private fun parseTime(time: String): LocalTime? {
        val parts = time.split(":")
        if (parts.size !in 2..3) return null
        val hour = parts[0].toIntOrNull() ?: return null
        val minute = parts[1].toIntOrNull() ?: return null
        return LocalTime.of(hour, minute)
    }

    private fun formatTimeDisplay(time: LocalTime): String {
        val hour = time.hour
        val minute = time.minute
        val amPm = if (hour < 12) "AM" else "PM"
        val displayHour = when {
            hour == 0 -> 12
            hour > 12 -> hour - 12
            else -> hour
        }
        return "%d:%02d %s".format(displayHour, minute, amPm)
    }

    private companion object {
        const val KID_SOS = "sos"
        const val WHO_IS_ASKING_WAIT_MS = 15_000L
        /** "Sent" must not still be on screen hours later. */
        const val SENT_SHOWN_MS = 10 * 60 * 1000L
    }
}
