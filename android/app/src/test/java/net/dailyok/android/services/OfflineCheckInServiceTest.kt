package net.dailyok.android.services

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.data.DailyOKDatabase
import net.dailyok.android.data.OfflineCheckIn
import net.dailyok.android.network.ApiService
import net.dailyok.android.network.DailyOKError
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowNetworkCapabilities
import java.io.IOException
import java.time.Instant

/** The real service, queue table and request builder; only the network is scripted. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class OfflineCheckInServiceTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val db = Room.inMemoryDatabaseBuilder(context, DailyOKDatabase::class.java).build()
    private val dao = db.offlineCheckInDao()
    private var respond: suspend MockRequestHandleScope.(FakeBackend.Call) -> HttpResponseData =
        { json("""{"success":true}""") }
    private val backend = FakeBackend(userId = "r1") { respond(it) }
    private val service by lazy {
        OfflineCheckInService(context, dao, CheckInService(backend.client, ApiService(backend.client)))
    }

    @Before
    fun online() = setOnline(true)

    @After
    fun close() = db.close()

    private fun setOnline(online: Boolean) {
        val manager = context.getSystemService(ConnectivityManager::class.java)
        val capabilities = ShadowNetworkCapabilities.newInstance()
        if (online) shadowOf(capabilities).addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        shadowOf(manager).setNetworkCapabilities(manager.activeNetwork, capabilities)
    }

    private fun sent() = backend.callsTo("process-checkin-response").map { it.json }
    private fun slots() = sent().map { it["slot_key"]?.jsonPrimitive?.content }

    private suspend fun checkIn(slotKey: String?) =
        service.performCheckIn("f1", "r1", requestId = null, slotKey = slotKey)

    private suspend fun queue(id: String, slotKey: String? = null, ageMs: Long = 1000, receiverId: String = "r1") {
        dao.insert(OfflineCheckIn(id, "f1", receiverId, null, "app", System.currentTimeMillis() - ageMs, false, slotKey))
    }

    @Test
    fun `an online check-in sends its slot and queues nothing`() = runBlocking {
        assertTrue(checkIn("08:00"))

        assertEquals(listOf("08:00"), slots())
        assertTrue(dao.getUnsynced().isEmpty())
    }

    @Test
    fun `with no connection the check-in is saved with its slot and not sent`() = runBlocking {
        setOnline(false)

        assertFalse(checkIn("20:00"))

        assertTrue(sent().isEmpty())
        assertEquals("20:00", dao.getUnsynced().single().slotKey)
        assertEquals(1, service.pendingOfflineCount.value)
        assertTrue(service.hasQueuedToday("f1", "r1"))
    }

    @Test
    fun `a connection lost mid-request also saves it`() = runBlocking {
        respond = { throw IOException("connection reset") }

        assertFalse(checkIn("20:00"))

        assertEquals("20:00", dao.getUnsynced().single().slotKey)
    }

    @Test
    fun `a refused check-in is reported, not called saved`() = runBlocking {
        respond = { json("""{"error":"Not a receiver"}""", 403) }

        val error = runCatching { checkIn(null) }.exceptionOrNull()

        assertTrue("got $error", error is DailyOKError.Rejected)
        assertTrue(dao.getUnsynced().isEmpty())
    }

    @Test
    fun `one row per window a day`() = runBlocking {
        setOnline(false)
        listOf("08:00", "08:00", "20:00", null, null).forEach { checkIn(it) }

        assertEquals(listOf("08:00", "20:00", null), dao.getUnsynced().map { it.slotKey })
    }

    @Test
    fun `replay sends each row's own slot and time, then deletes it`() = runBlocking {
        queue("a", "08:00", ageMs = 3000)
        queue("b", "20:00", ageMs = 2000)
        queue("c", null, ageMs = 1000)
        val times = dao.getUnsynced().map { Instant.ofEpochMilli(it.createdAt).toString() }

        service.syncPendingCheckIns()

        assertEquals(listOf("08:00", "20:00", null), slots())
        assertEquals(times, sent().map { it["occurred_at"]?.jsonPrimitive?.content })
        assertTrue(sent().none { "checkin_request_id" in it })
        assertTrue(dao.getUnsynced().isEmpty())
        assertEquals(0, service.pendingOfflineCount.value)
    }

    @Test
    fun `replay stops at the first failure and keeps every row`() = runBlocking {
        queue("a", "08:00", ageMs = 2000)
        queue("b", "20:00", ageMs = 1000)
        respond = { throw IOException("connection reset") }

        service.syncPendingCheckIns()

        assertEquals(setOf("08:00"), slots().toSet())
        assertEquals(listOf("a", "b"), dao.getUnsynced().map { it.id })
    }

    @Test
    fun `a row the server will never accept does not block the next`() = runBlocking {
        queue("a", "08:00", ageMs = 2000)
        queue("b", "20:00", ageMs = 1000)
        respond = { call ->
            if (call.json["slot_key"]?.jsonPrimitive?.content == "08:00") json("""{"error":"no"}""", 422)
            else json("""{"success":true}""")
        }

        service.syncPendingCheckIns()

        assertEquals(listOf("08:00", "20:00"), slots())
        assertTrue(dao.getUnsynced().isEmpty())
    }

    @Test
    fun `another account's rows wait for that account`() = runBlocking {
        queue("theirs", receiverId = "r2")

        service.syncPendingCheckIns()

        assertTrue(sent().isEmpty())
        assertEquals("theirs", dao.getUnsynced().single().id)
    }

    @Test
    fun `a row past the replay window is dropped, not sent`() = runBlocking {
        queue("stale", ageMs = OfflineCheckInService.MAX_REPLAY_AGE_MS + 60_000)

        service.syncPendingCheckIns()

        assertTrue(sent().isEmpty())
        assertTrue(dao.getUnsynced().isEmpty())
    }

    // MARK: occurred_at (US-IOS147)

    @Test
    fun `queued row timestamp is sent as RFC 3339 in UTC`() {
        // This string decides which local calendar day the server files the
        // check-in under, so the wire format is worth pinning.
        assertEquals("2026-03-13T18:30:00Z", Instant.ofEpochMilli(1_773_426_600_000L).toString())
    }

    @Test
    fun `replay window matches the server and iOS bound`() {
        // OCCURRED_AT_MAX_AGE_MS in edge-functions/shared/checkin-time.ts and
        // OfflineCheckInService.maxReplayAge on iOS. Past this bound the server
        // falls back to now(), which is the bug.
        assertEquals(7L * 24 * 60 * 60 * 1000, OfflineCheckInService.MAX_REPLAY_AGE_MS)
    }
}
