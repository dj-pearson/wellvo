package net.dailyok.android.viewmodels

import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import io.mockk.coEvery
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.network.ApiService
import net.dailyok.android.services.CheckInService
import net.dailyok.android.services.OfflineCheckInService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.Instant
import java.time.ZoneOffset

/** The receiver's home screen against a scripted server. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReceiverCheckInTest {

    /** A schedule zone where it is about noon now, whatever the clock on this machine says. */
    private val noonZone = ZoneOffset.ofHours(12 - Instant.now().atOffset(ZoneOffset.UTC).hour).id
        .let { if (it == "Z") "UTC" else it }

    private var settings = settingsJson()
    private var checkins = "[]"
    private var onRespond: suspend MockRequestHandleScope.(FakeBackend.Call) -> HttpResponseData =
        { json("""{"success":true}""") }

    private val backend = FakeBackend(userId = "r1") { call ->
        when (call.function) {
            "family_members" -> json(MEMBER)
            "receiver_settings" -> json("[$settings]")
            "checkins" -> json(if (call.method == "GET") checkins else "[]")
            "process-checkin-response" -> onRespond(call)
            else -> json("[]")
        }
    }
    private val pending = MutableStateFlow(0)
    private val checkInService = CheckInService(backend.client, ApiService(backend.client))
    private val offline = mockk<OfflineCheckInService>(relaxed = true) {
        every { isOffline } returns MutableStateFlow(false)
        every { pendingOfflineCount } returns pending
        coEvery { hasQueuedToday(any(), any()) } returns false
        coEvery { performCheckIn(any(), any(), any(), any(), any(), any()) } coAnswers {
            checkInService.checkIn(arg(0), arg(1), arg(2), arg(3), arg(4), slotKey = arg(5))
            true
        }
    }

    @Before
    fun setUp() = Dispatchers.setMain(Dispatchers.Unconfined)

    @After
    fun tearDown() = Dispatchers.resetMain()

    private fun settingsJson(schedule: String = """"schedule_type":"daily"""", timezone: String = "UTC") = """
        {"id":"s","family_member_id":"m","checkin_time":"09:00:00","timezone":"$timezone","grace_period_minutes":30,
         "reminder_interval_minutes":15,"escalation_enabled":true,"mood_tracking_enabled":true,
         "sms_escalation_enabled":false,"is_active":true,"location_tracking_enabled":false,
         "geofence_radius_meters":500,"location_alert_enabled":false,"receiver_mode":"standard",
         "schedule_paused":false,$schedule}"""

    private fun viewModel() = ReceiverViewModel(backend.client, checkInService, offline, mockk(relaxed = true))
        .also { it.await { state -> !state.isLoading } }

    private fun ReceiverViewModel.await(until: (ReceiverUiState) -> Boolean): ReceiverUiState = runBlocking {
        withTimeout(10_000) { uiState.first(until) }
    }

    private fun sent(): List<JsonObject> = backend.callsTo("process-checkin-response").map { it.json }

    @Test
    fun `I'm OK sends the window open now in the schedule's zone`() {
        val days = listOf("mon", "tue", "wed", "thu", "fri", "sat", "sun")
        val times = days.joinToString(",") { """"$it":["04:00","12:00","23:00"]""" }
        settings = settingsJson(""""schedule_type":"custom","custom_schedule":{"multiTimes":{$times}}""", noonZone)
        val viewModel = viewModel()
        assertNull(viewModel.uiState.value.errorMessage)

        viewModel.checkIn()
        viewModel.await { it.hasCheckedInToday }

        assertEquals("12:00", sent().single()["slot_key"]?.jsonPrimitive?.content)
    }

    @Test
    fun `I'm OK on a one-window day sends no slot`() {
        val viewModel = viewModel()

        viewModel.checkIn()
        viewModel.await { it.hasCheckedInToday }

        assertFalse("slot_key" in sent().single())
    }

    @Test
    fun `a queued check-in is shown as saved until the queue empties`() {
        coEvery { offline.performCheckIn(any(), any(), any(), any(), any(), any()) } returns false
        val viewModel = viewModel()

        viewModel.checkIn()
        val saved = viewModel.await { it.hasCheckedInToday }
        assertTrue(saved.checkInSavedOffline)
        assertFalse(saved.showMoodSelector)
        pending.value = 1

        checkins = """[{"id":"c1","receiver_id":"r1","family_id":"f1","source":"app","response_type":"ok",
            "checked_in_at":"${Instant.now()}"}]"""
        pending.value = 0

        val synced = viewModel.await { !it.checkInSavedOffline }
        assertTrue(synced.hasCheckedInToday)
        assertEquals("c1", synced.lastCheckIn?.id)
    }

    @Test
    fun `a check-in the server refused is not shown as made`() {
        onRespond = { json("""{"error":"Not a receiver in this family"}""", 403) }
        val viewModel = viewModel()

        viewModel.checkIn()

        val state = viewModel.await { it.errorMessage != null }
        assertFalse(state.hasCheckedInToday)
        assertEquals("Not a receiver in this family", state.errorMessage)
    }

    private companion object {
        const val MEMBER = """[{"id":"m","family_id":"f1","user_id":"r1","role":"receiver","status":"active",
            "invited_at":"2026-01-01T00:00:00Z","joined_at":"2026-01-01T00:00:00Z"}]"""
    }
}
