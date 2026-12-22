package net.dailyok.android.network

import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.Auth
import io.github.jan.supabase.auth.status.SessionStatus
import io.github.jan.supabase.exceptions.RestException
import io.github.jan.supabase.functions.functions
import io.ktor.client.call.body
import io.ktor.client.plugins.timeout
import io.ktor.client.request.setBody
import io.ktor.http.ContentType
import io.ktor.http.contentType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.datetime.Clock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import javax.inject.Inject
import javax.inject.Singleton

@Serializable
data class CheckInResponseRequest(
    val requestId: String? = null,
    val receiverId: String? = null,
    val familyId: String? = null,
    val mood: String? = null,
    val source: String = "app",
    val latitude: Double? = null,
    val longitude: Double? = null,
    val locationAccuracyMeters: Double? = null,
    val kidResponseType: String? = null,
    /** "ok" (default server-side), "need_help" or "call_me". */
    val responseType: String? = null,
    /** 0.0–1.0; the owner sees it with the check-in. */
    val batteryLevel: Double? = null,
    /**
     * RFC 3339 instant the check-in was actually made, for a check-in replayed
     * from the offline queue (US-IOS147). Null for a live check-in, where the
     * server's now() is the same instant.
     */
    val occurredAt: String? = null,
    /** Scheduled window this answers ("08:00"); null is a day-level check-in. */
    val slotKey: String? = null
)

@Serializable
data class OnDemandCheckinRequest(
    val receiverId: String,
    val familyId: String
)

@Serializable
data class ConfirmDeliveryRequest(
    val requestId: String
)

@Serializable
data class HeartbeatRequest(
    val batteryLevel: Double? = null,
    val appVersion: String? = null
)

@Serializable
data class ReportLocationRequest(
    val familyId: String,
    val latitude: Double,
    val longitude: Double,
    val accuracyMeters: Double? = null
)

@Serializable
data class InviteReceiverRequest(
    val familyId: String,
    val phone: String,
    val displayName: String,
    val receiverMode: String = "standard",
    /** "HH:mm", 24-hour. */
    val checkinTime: String? = null
)

/** What invite-receiver returns on create: everything the owner sends. */
@Serializable
data class InviteResponse(
    val success: Boolean? = null,
    @kotlinx.serialization.SerialName("invite_link")
    val inviteLink: String? = null,
    @kotlinx.serialization.SerialName("pairing_code")
    val pairingCode: String? = null,
    @kotlinx.serialization.SerialName("invite_message")
    val inviteMessage: String? = null
)

/** A successful join (accept / redeem-code). */
@Serializable
data class JoinResponse(
    val success: Boolean? = null,
    @kotlinx.serialization.SerialName("family_id")
    val familyId: String? = null,
    val role: String? = null,
    @kotlinx.serialization.SerialName("checkin_time")
    val checkinTime: String? = null,
    @kotlinx.serialization.SerialName("owner_name")
    val ownerName: String? = null
)

@Serializable
data class RedeemCodeResponse(
    val success: Boolean? = null,
    @kotlinx.serialization.SerialName("already_member")
    val alreadyMember: Boolean? = null,
    @kotlinx.serialization.SerialName("family_id")
    val familyId: String? = null,
    val role: String? = null,
    @kotlinx.serialization.SerialName("checkin_time")
    val checkinTime: String? = null,
    val name: String? = null,
    val error: String? = null
)

@Serializable
data class AutoJoinResponse(
    val matched: Boolean,
    @kotlinx.serialization.SerialName("already_member")
    val alreadyMember: Boolean? = null,
    @kotlinx.serialization.SerialName("family_id")
    val familyId: String? = null,
    val role: String? = null,
    @kotlinx.serialization.SerialName("checkin_time")
    val checkinTime: String? = null
)

data class AutoJoinResult(
    val familyId: String,
    val role: String,
    val checkinTime: String?
)

private val json = Json { ignoreUnknownKeys = true }

private const val SESSION_INIT_WAIT_MS = 2_000L
private const val SESSION_LOAD_WAIT_MS = 10_000L

@Singleton
class ApiService @Inject constructor(
    private val supabase: SupabaseClient
) {
    /**
     * Make the stored session available. supabase-kt drops it from memory when the
     * app goes to the background, so a notification answer or a worker would be
     * sent with the anon key and refused.
     */
    suspend fun ensureSession() {
        val auth = supabase.pluginManager.getPluginOrNull(Auth) ?: return
        try {
            // A new process is usually already loading it. Joining that load keeps
            // one refresh token from being used twice.
            withTimeoutOrNull(SESSION_INIT_WAIT_MS) { auth.awaitInitialization() }
            withTimeoutOrNull(SESSION_LOAD_WAIT_MS) {
                val session = auth.currentSessionOrNull()
                if (session == null) {
                    if (auth.sessionStatus.value is SessionStatus.Initializing) auth.loadFromStorage()
                } else if (session.expiresAt <= Clock.System.now()) {
                    auth.refreshCurrentSession()
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // The request itself reports what is wrong (offline, signed out).
        }
    }

    private suspend fun invokeFunction(
        functionName: String,
        body: JsonObject,
        timeoutMs: Long? = null,
        maxAttempts: Int = 3
    ): String {
        ensureSession()
        return withRetry(maxAttempts) {
            try {
                val response = if (timeoutMs == null) {
                    supabase.functions.invoke(function = functionName, body = body)
                } else {
                    supabase.functions.invoke(functionName) {
                        contentType(ContentType.Application.Json)
                        setBody(body.toString())
                        // OkHttp gives up on a silent socket after 10 seconds by
                        // itself, so the request timeout alone is not enough.
                        timeout {
                            requestTimeoutMillis = timeoutMs
                            socketTimeoutMillis = timeoutMs
                        }
                    }
                }
                val statusCode = response.status.value
                val responseBody = response.body<String>()

                when {
                    statusCode in 200..299 -> responseBody
                    statusCode == 401 || statusCode == 403 -> throw DailyOKError.Auth()
                    statusCode == 404 -> throw DailyOKError.NotFound()
                    statusCode in 500..599 -> throw DailyOKError.ServerError()
                    else -> throw DailyOKError.Unknown("Unexpected status: $statusCode")
                }
            } catch (e: DailyOKError) {
                throw e
            } catch (e: CancellationException) {
                currentCoroutineContext().ensureActive()
                throw DailyOKError.Network("Request timed out.")
            } catch (e: RestException) {
                // supabase-kt throws for any non-2xx before the status checks
                // above run, and its message carries the request URL and
                // headers — which the old catch-all showed to users as a
                // "network error". Use the function's own "error" text.
                throw rejection(e.statusCode, e.error)
            } catch (e: java.net.UnknownHostException) {
                throw DailyOKError.Offline()
            } catch (e: java.net.SocketTimeoutException) {
                throw DailyOKError.Network("Request timed out.")
            } catch (e: Exception) {
                // supabase-kt rewraps the cause, so an UnknownHostException
                // arrives here with only its message.
                if (e.message.orEmpty().contains("Unable to resolve host")) throw DailyOKError.Offline()
                throw DailyOKError.Network(e.message ?: "Network error")
            }
        }
    }

    private fun rejection(status: Int, body: String): DailyOKError {
        val serverMessage = runCatching {
            json.parseToJsonElement(body).jsonObject["error"]?.jsonPrimitive?.contentOrNull
        }.getOrNull()
        return when (status) {
            401 -> DailyOKError.Auth()
            in 500..599 -> DailyOKError.ServerError()
            429 -> DailyOKError.Rejected(status, serverMessage ?: "Too many attempts. Please wait and try again.")
            else -> DailyOKError.Rejected(status, serverMessage ?: "Something went wrong. Please try again.")
        }
    }

    suspend fun processCheckinResponse(
        request: CheckInResponseRequest,
        timeoutMs: Long? = null,
        maxAttempts: Int = 3
    ): String {
        // The edge function accepts either `checkin_request_id` (notification
        // response path) or `receiver_id` + `family_id` (manual check-in
        // without a pending request). Send whichever the caller provided.
        return invokeFunction("process-checkin-response", buildJsonObject {
            request.requestId?.let { put("checkin_request_id", it) }
            request.receiverId?.let { put("receiver_id", it) }
            request.familyId?.let { put("family_id", it) }
            request.mood?.let { put("mood", it) }
            put("source", request.source)
            request.latitude?.let { put("latitude", it) }
            request.longitude?.let { put("longitude", it) }
            request.locationAccuracyMeters?.let { put("location_accuracy_meters", it) }
            request.kidResponseType?.let { put("kid_response_type", it) }
            // Without response_type the server records "ok": "I Need Help"
            // and "Call Me" from a notification were logged as fine and no
            // urgent alert reached the owner.
            request.responseType?.let { put("response_type", it) }
            request.batteryLevel?.let { put("battery_level", it) }
            // US-IOS147. Without this the server stamps checked_in_at with
            // now(), so a check-in queued Monday and synced Thursday is
            // recorded as a Thursday check-in nobody made and the owner's
            // dashboard reads "checked in today" for someone who has not
            // touched their phone in three days.
            request.occurredAt?.let { put("occurred_at", it) }
            request.slotKey?.let { put("slot_key", it) }
        }, timeoutMs, maxAttempts)
    }

    suspend fun onDemandCheckin(request: OnDemandCheckinRequest): String {
        return invokeFunction("on-demand-checkin", buildJsonObject {
            put("receiver_id", request.receiverId)
            put("family_id", request.familyId)
        })
    }

    suspend fun confirmDelivery(request: ConfirmDeliveryRequest): String {
        return invokeFunction("confirm-delivery", buildJsonObject {
            put("checkin_request_id", request.requestId)
        })
    }

    suspend fun heartbeat(request: HeartbeatRequest): String {
        return invokeFunction("heartbeat", buildJsonObject {
            request.batteryLevel?.let { put("battery_level", it) }
            request.appVersion?.let { put("app_version", it) }
        })
    }

    suspend fun reportLocation(request: ReportLocationRequest): String {
        return invokeFunction("report-location", buildJsonObject {
            put("family_id", request.familyId)
            put("latitude", request.latitude)
            put("longitude", request.longitude)
            request.accuracyMeters?.let { put("accuracy_meters", it) }
        })
    }

    suspend fun inviteReceiver(request: InviteReceiverRequest): InviteResponse {
        // The server requires `name` (it never read display_name, so every
        // Android invite was a 400) and uses checkin_time / timezone.
        val responseBody = invokeFunction("invite-receiver", buildJsonObject {
            put("family_id", request.familyId)
            put("phone", request.phone)
            put("name", request.displayName)
            put("display_name", request.displayName)
            put("receiver_mode", request.receiverMode)
            request.checkinTime?.let { put("checkin_time", it) }
            put("timezone", java.time.ZoneId.systemDefault().id)
        })
        return json.decodeFromString<InviteResponse>(responseBody)
    }

    /**
     * Redeem an invite link's token (invite-receiver, action "accept").
     *
     * `accepts_viewer`, here and below: this build opens the viewer home for a viewer
     * invite. Without it the server refuses those and asks for an app update.
     */
    suspend fun acceptInvite(token: String): JoinResponse {
        val responseBody = invokeFunction("invite-receiver", buildJsonObject {
            put("action", "accept")
            put("token", token)
            put("accepts_viewer", true)
            put("timezone", java.time.ZoneId.systemDefault().id)
        })
        return json.decodeFromString<JoinResponse>(responseBody)
    }

    /**
     * What an invite is for, before anyone accepts it. Give the link's [token] or the
     * [code]. A server without this route answers 404 and joins nobody.
     */
    suspend fun previewInvite(token: String? = null, code: String? = null): net.dailyok.android.data.models.InvitePreview {
        val responseBody = invokeFunction("preview-invite", buildJsonObject {
            token?.let { put("token", it) }
            code?.let { put("code", it) }
            put("accepts_viewer", true)
        })
        return json.decodeFromString(responseBody)
    }

    suspend fun redeemCode(code: String): RedeemCodeResponse {
        val responseBody = invokeFunction("redeem-code", buildJsonObject {
            put("code", code)
            put("accepts_viewer", true)
            put("timezone", java.time.ZoneId.systemDefault().id)
        })
        return json.decodeFromString<RedeemCodeResponse>(responseBody)
    }

    suspend fun autoJoin(): AutoJoinResponse {
        val responseBody = invokeFunction("auto-join", buildJsonObject {
            put("accepts_viewer", true)
            put("timezone", java.time.ZoneId.systemDefault().id)
        })
        return json.decodeFromString<AutoJoinResponse>(responseBody)
    }

    fun checkAutoJoinResult(response: AutoJoinResponse): AutoJoinResult? {
        if (!response.matched) return null
        return AutoJoinResult(
            familyId = response.familyId ?: "",
            role = response.role ?: "receiver",
            checkinTime = response.checkinTime
        )
    }

    suspend fun subscriptionWebhook(payload: JsonObject): String {
        return invokeFunction("subscription-webhook", payload)
    }
}
