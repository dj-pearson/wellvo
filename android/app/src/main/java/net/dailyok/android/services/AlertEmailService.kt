package net.dailyok.android.services

import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.auth
import io.github.jan.supabase.postgrest.exception.PostgrestRestException
import io.github.jan.supabase.postgrest.postgrest
import io.github.jan.supabase.postgrest.query.Columns
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import net.dailyok.android.network.DailyOKError
import java.time.Instant
import javax.inject.Inject
import javax.inject.Singleton

/**
 * The signed-in user's choice about alert emails, and where they would go.
 * [address] is null when the account has no confirmed one, so no email can be sent.
 */
data class AlertEmailSettings(val isOn: Boolean, val address: String?)

/** Reads and writes email_preferences.safety_alerts (migration 00062). */
@Singleton
class AlertEmailService @Inject constructor(private val supabase: SupabaseClient) {

    @Serializable
    private data class Row(@SerialName("safety_alerts") val safetyAlerts: Boolean)

    /** Null when the server has no email_preferences table yet. */
    suspend fun load(): AlertEmailSettings? {
        // The stored session is read in the background when the app starts.
        supabase.auth.awaitInitialization()
        val rows = try {
            supabase.postgrest.from("email_preferences")
                .select(Columns.list("safety_alerts")) { filter { eq("user_id", userId()) } }
                .decodeList<Row>()
        } catch (e: PostgrestRestException) {
            if (e.code in MISSING_TABLE) return null
            throw e
        }
        // Asks the server: the session can hold the user as they were at sign-in,
        // before they confirmed an address.
        val user = try {
            supabase.auth.retrieveUserForCurrentSession(updateSession = false)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            supabase.auth.currentUserOrNull()
        }
        return AlertEmailSettings(
            // No row means the default, which is off.
            isOn = rows.firstOrNull()?.safetyAlerts ?: false,
            // The rule of email_address_for() in 00062. Not users.email, which the app can
            // set to anything, and not confirmedAt, which a phone number also sets.
            address = user?.takeIf { it.emailConfirmedAt != null }?.email?.trim()?.ifEmpty { null }
        )
    }

    /** Doesn't name `lifecycle`, so the upsert leaves the other category as it is. */
    suspend fun save(isOn: Boolean) {
        supabase.postgrest.from("email_preferences").upsert(
            buildJsonObject {
                put("user_id", userId())
                put("safety_alerts", isOn)
                put("updated_at", Instant.now().toString())
            }
        ) { onConflict = "user_id" }
    }

    private fun userId(): String =
        supabase.auth.currentUserOrNull()?.id ?: throw DailyOKError.Auth("Not signed in.")

    private companion object {
        /** PostgREST's and Postgres's codes for "no such table". */
        val MISSING_TABLE = setOf("PGRST205", "42P01")
    }
}
