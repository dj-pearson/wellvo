package net.dailyok.android.services

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.auth
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import net.dailyok.android.data.models.CheckIn
import net.dailyok.android.data.models.CheckInRequest
import net.dailyok.android.data.models.CheckInRequestStatus
import net.dailyok.android.data.models.PromptDelivery
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentSendResult
import net.dailyok.android.network.ApiService
import net.dailyok.android.network.CheckInResponseRequest
import net.dailyok.android.network.ConfirmDeliveryRequest
import net.dailyok.android.network.OnDemandCheckinRequest
import net.dailyok.android.network.DailyOKError
import java.time.Duration
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class CheckInService @Inject constructor(
    private val supabase: SupabaseClient,
    private val apiService: ApiService
) {
    /** The signed-in user, loading the stored session first when running in the background. */
    suspend fun currentUserId(): String? {
        apiService.ensureSession()
        return supabase.auth.currentUserOrNull()?.id
    }

    suspend fun checkIn(
        familyId: String,
        receiverId: String,
        requestId: String?,
        mood: String? = null,
        source: String = "app",
        latitude: Double? = null,
        longitude: Double? = null,
        locationAccuracy: Double? = null,
        kidResponseType: String? = null,
        occurredAt: String? = null,
        slotKey: String? = null
    ): String {
        try {
            // Pass both the request id (if responding to a scheduled/on-demand
            // notification) and the receiver/family ids (so the edge function
            // can still record the check-in when there's no pending request,
            // e.g. user tapped "I'm OK" manually outside a notification).
            return apiService.processCheckinResponse(
                CheckInResponseRequest(
                    requestId = requestId,
                    receiverId = receiverId,
                    familyId = familyId,
                    mood = mood,
                    source = source,
                    latitude = latitude,
                    longitude = longitude,
                    locationAccuracyMeters = locationAccuracy,
                    kidResponseType = kidResponseType,
                    occurredAt = occurredAt,
                    slotKey = slotKey
                )
            )
        } catch (e: DailyOKError) {
            throw e
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Check-in failed.")
        }
    }

    suspend fun respondToCheckIn(
        requestId: String,
        source: String = "notification",
        responseType: String? = null,
        latitude: Double? = null,
        longitude: Double? = null,
        locationAccuracy: Double? = null,
        batteryLevel: Double? = null,
        slotKey: String? = null
    ): String {
        try {
            return apiService.processCheckinResponse(
                CheckInResponseRequest(
                    requestId = requestId,
                    source = source,
                    latitude = latitude,
                    longitude = longitude,
                    locationAccuracyMeters = locationAccuracy,
                    responseType = responseType,
                    batteryLevel = batteryLevel,
                    slotKey = slotKey
                )
            )
        } catch (e: DailyOKError) {
            throw e
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to respond to check-in.")
        }
    }

    /**
     * Ask the family for help or a call. Goes to process-checkin-response even
     * when today's check-in is done: that is what alerts them; writing to the
     * check-in row alerts nobody. Pass [requestId] for a notification answer, or
     * [familyId] and [receiverId] from inside the app.
     */
    suspend fun sendUrgentResponse(
        kind: UrgentKind,
        requestId: String? = null,
        familyId: String? = null,
        receiverId: String? = null,
        source: String = "app",
        kidResponseType: String? = null,
        latitude: Double? = null,
        longitude: Double? = null,
        locationAccuracy: Double? = null,
        batteryLevel: Double? = null,
        slotKey: String? = null,
        maxAttempts: Int = 3
    ): UrgentSendResult {
        try {
            val body = apiService.processCheckinResponse(
                CheckInResponseRequest(
                    requestId = requestId,
                    receiverId = receiverId,
                    familyId = familyId,
                    source = source,
                    latitude = latitude,
                    longitude = longitude,
                    locationAccuracyMeters = locationAccuracy,
                    kidResponseType = kidResponseType,
                    responseType = kind.responseType,
                    batteryLevel = batteryLevel,
                    slotKey = slotKey
                ),
                timeoutMs = URGENT_TIMEOUT_MS,
                maxAttempts = maxAttempts
            )
            return parseUrgentResult(body)
        } catch (e: DailyOKError) {
            throw e
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to send your request.")
        }
    }

    suspend fun confirmDelivery(checkinRequestId: String) {
        try {
            apiService.confirmDelivery(ConfirmDeliveryRequest(requestId = checkinRequestId))
        } catch (e: DailyOKError) {
            throw e
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to confirm delivery.")
        }
    }

    suspend fun sendOnDemandCheckIn(familyId: String, receiverId: String): PromptDelivery {
        try {
            return parsePromptDelivery(
                apiService.onDemandCheckin(OnDemandCheckinRequest(receiverId = receiverId, familyId = familyId))
            )
        } catch (e: DailyOKError) {
            throw e
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to send on-demand check-in.")
        }
    }

    /// "Today" must be evaluated in the receiver's IANA zone (from
    /// users.timezone), not the viewer's device zone — otherwise an owner in a
    /// different region sees Pending even after the receiver tapped I'm OK.
    suspend fun todayCheckInStatus(receiverId: String, familyId: String, timezone: String? = null): CheckIn? {
        try {
            val zoneId = try {
                timezone?.let { ZoneId.of(it) } ?: ZoneId.systemDefault()
            } catch (_: Exception) { ZoneId.systemDefault() }
            val startOfDay = ZonedDateTime.now(zoneId).toLocalDate().atStartOfDay(zoneId).toInstant()
            val endOfDay = startOfDay.plus(Duration.ofDays(1))
            val iso = DateTimeFormatter.ISO_INSTANT
            val startISO = iso.format(startOfDay)
            val endISO = iso.format(endOfDay)
            android.util.Log.i(
                "CheckInService",
                "todayCheckInStatus query: receiver=$receiverId tz=${timezone ?: "device"} window=[$startISO, $endISO)"
            )

            val candidate = supabase.postgrest.from("checkins")
                .select {
                    filter { eq("receiver_id", receiverId) }
                    filter { eq("family_id", familyId) }
                    filter { gte("checked_in_at", startISO) }
                    filter { lt("checked_in_at", endISO) }
                    // A day can hold a row per window; the newest is the one
                    // just made, which mood and place labels are written to.
                    order("checked_in_at", io.github.jan.supabase.postgrest.query.Order.DESCENDING)
                    limit(1)
                }
                .decodeSingleOrNull<CheckIn>()

            android.util.Log.i(
                "CheckInService",
                "todayCheckInStatus returned: ${candidate?.checkedInAt ?: "null"}"
            )

            if (candidate == null) return null

            // Defensive client-side verification — reject rows whose timestamp
            // doesn't actually fall within today's local-day window. Protects
            // against stray rows with server-side clock drift or any filter
            // quirk that might slip past the gte/lt guards above.
            if (!isWithinLocalToday(candidate.checkedInAt, timezone)) {
                android.util.Log.w(
                    "CheckInService",
                    "Discarding out-of-window check-in: ${candidate.checkedInAt} (window $startISO .. $endISO)"
                )
                return null
            }
            return candidate
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to check today's status.")
        }
    }

    suspend fun checkInHistory(receiverId: String, familyId: String, days: Int): List<CheckIn> {
        try {
            val startDate = LocalDate.now().minusDays(days.toLong())
                .format(DateTimeFormatter.ISO_LOCAL_DATE)
            return supabase.postgrest.from("checkins")
                .select {
                    filter { eq("receiver_id", receiverId) }
                    filter { eq("family_id", familyId) }
                    filter { gte("checked_in_at", "${startDate}T00:00:00") }
                }
                .decodeList<CheckIn>()
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to fetch check-in history.")
        }
    }

    suspend fun checkInHistoryPaginated(
        receiverId: String,
        familyId: String,
        days: Int,
        limit: Int,
        offset: Int
    ): List<CheckIn> {
        try {
            val startDate = LocalDate.now().minusDays(days.toLong())
                .format(DateTimeFormatter.ISO_LOCAL_DATE)
            return supabase.postgrest.from("checkins")
                .select {
                    filter { eq("receiver_id", receiverId) }
                    filter { eq("family_id", familyId) }
                    filter { gte("checked_in_at", "${startDate}T00:00:00") }
                    order("checked_in_at", io.github.jan.supabase.postgrest.query.Order.DESCENDING)
                    range(offset.toLong(), (offset + limit - 1).toLong())
                }
                .decodeList<CheckIn>()
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to fetch check-in history.")
        }
    }

    /**
     * The newest request from today that an "I'm OK" would still answer: one that
     * is pending, or a scheduled window already marked missed. A missed day-level
     * request doesn't count once there is a check-in, because the server answers
     * a second one with the first. Null when there is none or it can't be read.
     */
    suspend fun latestOpenRequest(receiverId: String, familyId: String, timezone: String? = null): CheckInRequest? {
        try {
            val zone = try {
                timezone?.let { ZoneId.of(it) } ?: ZoneId.systemDefault()
            } catch (_: Exception) { ZoneId.systemDefault() }
            val startOfDay = LocalDate.now(zone).atStartOfDay(zone).toInstant()
            return supabase.postgrest.from("checkin_requests")
                .select {
                    filter { eq("receiver_id", receiverId) }
                    filter { eq("family_id", familyId) }
                    filter { isIn("status", listOf("pending", "missed")) }
                    filter { gte("created_at", startOfDay.toString()) }
                    order("created_at", io.github.jan.supabase.postgrest.query.Order.DESCENDING)
                }
                .decodeList<CheckInRequest>()
                .firstOrNull { it.status == CheckInRequestStatus.Pending || it.slotKey != null }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            return null
        }
    }

    /// Fetches check-ins for a family that fall within today's window. The
    /// window must be wide enough to cover every receiver's local "today",
    /// because receivers in different timezones have different day boundaries.
    /// We query a 48-hour window (starting 24h before the owner's local
    /// midnight) and let callers filter per-receiver using each receiver's
    /// own timezone.
    suspend fun todayCheckInsForFamily(familyId: String): List<CheckIn> {
        try {
            // Timezone offsets span roughly UTC-12 to UTC+14, so a receiver's
            // "today" can start up to 14h before and end up to 12h after the
            // owner's. A ±24h window around now is plenty to cover every
            // family member's local day regardless of zone.
            val now = java.time.Instant.now()
            val windowStart = now.minus(Duration.ofHours(24))
            val windowEnd = now.plus(Duration.ofHours(24))
            val iso = DateTimeFormatter.ISO_INSTANT
            return supabase.postgrest.from("checkins")
                .select {
                    filter { eq("family_id", familyId) }
                    filter { gte("checked_in_at", iso.format(windowStart)) }
                    filter { lt("checked_in_at", iso.format(windowEnd)) }
                }
                .decodeList<CheckIn>()
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to fetch today's check-ins.")
        }
    }

    /// True if `checkedInAtIso` falls within "today" in the given IANA
    /// timezone. Used to filter the wide family-level query down to each
    /// receiver's local day.
    fun isWithinLocalToday(checkedInAtIso: String, timezone: String?): Boolean {
        return try {
            val zone = try {
                timezone?.let { ZoneId.of(it) } ?: ZoneId.systemDefault()
            } catch (_: Exception) { ZoneId.systemDefault() }
            val instant = try {
                java.time.OffsetDateTime.parse(checkedInAtIso).toInstant()
            } catch (_: Exception) {
                // Fall back to treating a bare local timestamp as UTC, which
                // matches how Postgres timestamptz values are typically sent
                // when the trailing offset is omitted.
                java.time.Instant.parse("${checkedInAtIso.trimEnd('Z')}Z")
            }
            val localDate = instant.atZone(zone).toLocalDate()
            val today = ZonedDateTime.now(zone).toLocalDate()
            localDate == today
        } catch (_: Exception) {
            false
        }
    }

    suspend fun familyCheckInHistory(familyId: String, days: Int): List<CheckIn> {
        try {
            val startDate = LocalDate.now().minusDays(days.toLong())
                .format(DateTimeFormatter.ISO_LOCAL_DATE)
            return supabase.postgrest.from("checkins")
                .select {
                    filter { eq("family_id", familyId) }
                    filter { gte("checked_in_at", "${startDate}T00:00:00") }
                }
                .decodeList<CheckIn>()
        } catch (e: Exception) {
            throw DailyOKError.Unknown(e.message ?: "Failed to fetch family check-in history.")
        }
    }

    companion object {
        /** The server texts, calls and pushes before it answers, which can take most of this. */
        const val URGENT_TIMEOUT_MS = 30_000L

        private val json = Json { ignoreUnknownKeys = true }

        /** Lenient: an unreadable check-in row must not turn a delivered alert into a failure. */
        internal fun parseUrgentResult(body: String): UrgentSendResult {
            val answer = runCatching { json.parseToJsonElement(body) as? JsonObject }.getOrNull()
            return UrgentSendResult(
                alerted = (answer?.get("alerted") as? JsonPrimitive)?.booleanOrNull,
                checkIn = answer?.get("checkin")?.let {
                    runCatching { json.decodeFromJsonElement<CheckIn>(it) }.getOrNull()
                }
            )
        }

        /** Lenient: the server made the request, so an answer without the field is not a failure. */
        internal fun parsePromptDelivery(body: String): PromptDelivery {
            val answer = runCatching { json.parseToJsonElement(body) as? JsonObject }.getOrNull()
            return PromptDelivery.from(
                deviceReached = (answer?.get("device_reached") as? JsonPrimitive)?.booleanOrNull,
                channel = (answer?.get("channel") as? JsonPrimitive)?.contentOrNull
            )
        }

        /** 0.0 to 1.0, the range the server accepts; anything else is a 400. */
        fun getBatteryLevel(context: Context): Double? {
            val intentFilter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
            val batteryStatus = context.registerReceiver(null, intentFilter) ?: return null
            val level = batteryStatus.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = batteryStatus.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
            if (level < 0 || scale <= 0) return null
            return (level.toDouble() / scale.toDouble()).coerceIn(0.0, 1.0)
        }
    }
}
