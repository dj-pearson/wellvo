package net.dailyok.android.network

import io.github.jan.supabase.auth.auth
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.testing.FakeBackend
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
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
}
