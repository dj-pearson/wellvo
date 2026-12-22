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
    private fun buttons(vararg extra: Pair<String, String>): List<Intent> =
        deliver("type" to "CHECKIN_REQUEST", "request_id" to "req-1", *extra).actions
            .map { shadowOf(it.actionIntent).savedIntent }

    private fun deliver(vararg push: Pair<String, String>): android.app.Notification {
        push(*push)
        return shadowOf(notifications).allNotifications.single()
    }

    private fun push(vararg push: Pair<String, String>) {
        val service = Robolectric.buildService(DailyOKFirebaseMessagingService::class.java).get().apply {
            secureStorage = mockk(relaxed = true)
            checkInService = mockk(relaxed = true)
            pushNotificationService = mockk(relaxed = true)
        }
        val data = Bundle().apply {
            push.forEach { (key, value) -> putString(key, value) }
        }
        service.onMessageReceived(RemoteMessage(data))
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

    @Test
    fun `a tapped alert says who it is about, and whether it was sent to a viewer`() {
        fun tapped(vararg push: Pair<String, String>): Pair<String?, Boolean> {
            notifications.cancelAll()
            val intent = shadowOf(deliver("receiver_id" to "mom", *push).contentIntent).savedIntent
            return intent.getStringExtra("receiver_id") to intent.getBooleanExtra("for_viewer", false)
        }
        assertEquals("mom" to true, tapped("type" to "viewer_alert"))
        assertEquals("mom" to true, tapped("type" to "urgent_alert", "recipient_role" to "viewer"))
        assertEquals("mom" to false, tapped("type" to "urgent_alert", "recipient_role" to "owner"))
        assertEquals("mom" to false, tapped("type" to "owner_alert"))
        assertEquals("mom" to false, tapped("type" to "low_battery_alert"))
    }

    @Test
    fun `alerts about two people are both shown, and a repeat replaces its first`() {
        for (type in listOf("viewer_alert", "owner_alert")) {
            notifications.cancelAll()
            fun missed(person: String, request: String) =
                push("type" to type, "title" to "Family Alert", "receiver_id" to person, "checkin_request_id" to request)
            missed("mom", "r1")
            missed("sol", "r2")
            missed("mom", "r1")
            val shown = shadowOf(notifications).allNotifications
                .map { shadowOf(it.contentIntent).savedIntent.getStringExtra("receiver_id") }
            assertEquals(type, listOf("mom", "sol"), shown.sortedBy { it })
        }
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
