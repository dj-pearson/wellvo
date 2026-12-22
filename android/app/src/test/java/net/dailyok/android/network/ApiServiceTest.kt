package net.dailyok.android.network

import io.github.jan.supabase.auth.auth
import io.ktor.client.plugins.HttpTimeoutCapability
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.testing.FakeBackend
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ApiServiceTest {

    @Test
    fun `slot_key goes on the wire when the check-in answers a window`() = runTest {
        val backend = FakeBackend()
        ApiService(backend.client).processCheckinResponse(
            CheckInResponseRequest(receiverId = "r1", familyId = "f1", slotKey = "20:00")
        )

        val body = backend.callsTo("process-checkin-response").single().json
        assertEquals("20:00", body["slot_key"]?.jsonPrimitive?.content)
        assertEquals("r1", body["receiver_id"]?.jsonPrimitive?.content)
    }

    @Test
    fun `a day-level check-in sends no slot_key`() = runTest {
        val backend = FakeBackend()
        ApiService(backend.client).processCheckinResponse(CheckInResponseRequest(requestId = "req"))

        assertFalse("slot_key" in backend.callsTo("process-checkin-response").single().json)
    }

    /** The server refuses a viewer invite to an app that doesn't say it has a viewer home. */
    @Test
    fun `every way of joining says this app can open a viewer invite`() = runTest {
        val backend = FakeBackend()
        val api = ApiService(backend.client)
        runCatching { api.acceptInvite("t") }
        runCatching { api.redeemCode("123456") }
        runCatching { api.autoJoin() }

        for (function in listOf("invite-receiver", "redeem-code", "auto-join")) {
            assertEquals(function, "true", backend.callsTo(function).single().json["accepts_viewer"]?.jsonPrimitive?.content)
        }
    }

    @Test
    fun `a request from the background uses the stored session, not the anon key`() = runTest {
        val backend = FakeBackend()
        // What supabase-kt does to the session when the app leaves the foreground.
        backend.client.auth.awaitInitialization()
        val auth = backend.client.auth
        auth.javaClass.getMethod("resetLoadingState").invoke(auth)
        assertNull(auth.currentSessionOrNull())

        ApiService(backend.client).heartbeat(HeartbeatRequest(appVersion = "1"))

        assertEquals(FakeBackend.USER_TOKEN, backend.callsTo("heartbeat").single().token)
    }

    @Test
    fun `an urgent request waits longer than the library's ten seconds`() = runTest {
        val backend = FakeBackend()
        ApiService(backend.client).processCheckinResponse(CheckInResponseRequest(requestId = "req"), timeoutMs = 30_000)

        val timeout = backend.callsTo("process-checkin-response").single().request.getCapabilityOrNull(HttpTimeoutCapability)
        assertEquals(30_000L, timeout?.requestTimeoutMillis)
        assertEquals(30_000L, timeout?.socketTimeoutMillis)
    }

    @Test
    fun `an unresolved host is offline, a dropped connection is not`() = runTest {
        suspend fun failing(message: String) = runCatching {
            ApiService(FakeBackend { throw java.io.IOException(message) }.client).confirmDelivery(ConfirmDeliveryRequest("r"))
        }.exceptionOrNull()

        val unresolved = failing("Unable to resolve host \"functions.test\": No address associated with hostname")
        assertTrue("got $unresolved", unresolved is DailyOKError.Offline)
        val dropped = failing("Connection reset")
        assertTrue("got $dropped", dropped is DailyOKError.Network)
    }
}
