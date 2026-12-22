package net.dailyok.android.services

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.test.core.app.ApplicationProvider
import com.google.firebase.messaging.RemoteMessage
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import io.mockk.mockk
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** From the push that asks for a check-in to the request its buttons send. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class CheckInNotificationTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val notifications = context.getSystemService(NotificationManager::class.java)
    private var respond: suspend MockRequestHandleScope.(FakeBackend.Call) -> HttpResponseData =
        { json("""{"success":true}""") }
    private val backend = FakeBackend { respond(it) }
    private val checkInService = CheckInService(backend.client, ApiService(backend.client))

    /** Deliver the push and return the intents behind its three buttons. */
    private fun buttons(vararg extra: Pair<String, String>): List<Intent> {
        val service = Robolectric.buildService(DailyOKFirebaseMessagingService::class.java).get().apply {
            secureStorage = mockk(relaxed = true)
            checkInService = mockk(relaxed = true)
            pushNotificationService = mockk(relaxed = true)
        }
        val data = Bundle().apply {
            putString("type", "CHECKIN_REQUEST")
            putString("request_id", "req-1")
            extra.forEach { (key, value) -> putString(key, value) }
        }
        service.onMessageReceived(RemoteMessage(data))
        return shadowOf(notifications).allNotifications.single().actions
            .map { shadowOf(it.actionIntent).savedIntent }
    }

    private fun tap(button: Intent) = runBlocking {
        CheckInNotificationReceiver().also { it.checkInService = checkInService }.respond(context, button)
        backend.callsTo("process-checkin-response").last().json
    }

    @Test
    fun `every button passes on the window from the push`() {
        val sent = buttons("slot_key" to "20:00").map(::tap)

        assertEquals(listOf("20:00", "20:00", "20:00"), sent.map { it["slot_key"]?.jsonPrimitive?.content })
        assertEquals(listOf("ok", "need_help", "call_me"), sent.map { it["response_type"]?.jsonPrimitive?.content })
        assertEquals(setOf("req-1"), sent.map { it["checkin_request_id"]?.jsonPrimitive?.content }.toSet())
    }

    @Test
    fun `a push without a window sends none`() {
        assertFalse("slot_key" in tap(buttons().first()))
    }

    /** Title of what the receiver sees after tapping [button]. */
    private fun resultOf(button: Intent): String? {
        notifications.cancelAll()
        tap(button)
        return shadowOf(notifications).allNotifications.singleOrNull()?.extras?.getString("android.title")
    }

    @Test
    fun `asking for help from the notification says how it ended`() {
        val (ok, help, call) = buttons()

        respond = { json("""{"success":true,"alerted":true}""") }
        assertEquals("Sent to your family", resultOf(help))
        assertEquals("Sent to your family", resultOf(call))

        respond = { json("""{"success":true,"alerted":false}""") }
        assertEquals("Not sent", resultOf(help))

        respond = { json("""{"success":true}""") }
        assertEquals("Not confirmed", resultOf(help))

        respond = { json("""{"error":"Your family could not be alerted","alerted":false}""", 503) }
        assertEquals("Not sent", resultOf(call))

        respond = { throw java.io.IOException("Connection reset") }
        assertEquals("Not confirmed", resultOf(call))

        respond = { json("""{"success":true}""") }
        assertEquals("I'm OK stays quiet", null, resultOf(ok))
    }

    @Test
    fun `an I'm OK that failed still says so`() {
        val ok = buttons().first()
        respond = { json("""{"error":"no"}""", 403) }

        assertEquals("Your check-in didn't send", resultOf(ok))
    }
}
