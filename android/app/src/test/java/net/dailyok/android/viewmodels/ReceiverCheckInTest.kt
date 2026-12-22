package net.dailyok.android.viewmodels

import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.data.models.CheckInResponseType
import net.dailyok.android.data.models.UrgentFailure
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.network.ApiService
import net.dailyok.android.services.BackgroundReporting
import net.dailyok.android.services.CheckInService
import net.dailyok.android.services.FamilyService
import net.dailyok.android.services.OfflineCheckInService
import net.dailyok.android.services.UrgentContacts
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.testing.MainThreadRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.Instant
import java.time.ZoneOffset

/** The receiver's home screen against a scripted server. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReceiverCheckInTest {

    /** A schedule zone where it is about noon now, whatever the clock on this machine says. */
    private val noonZone = ZoneOffset.ofHours(12 - Instant.now().atOffset(ZoneOffset.UTC).hour).id
        .let { if (it == "Z") "UTC" else it }

    private var settings = settingsJson()
    private var checkins = "[]"
    private var requests = "[]"
    private var serverDown = false
    private var holdRequests: CompletableDeferred<Unit>? = null
    private var onRespond: suspend MockRequestHandleScope.(FakeBackend.Call) -> HttpResponseData =
        { json("""{"success":true}""") }

    private val backend = FakeBackend(userId = "r1") { call ->
        if (serverDown) throw java.io.IOException("Network is unreachable")
        if (call.function == "checkin_requests") {
            val answer = requests
            holdRequests?.await()
            return@FakeBackend json(answer)
        }
        when (call.function) {
            "family_members" -> json(MEMBER)
            "receiver_settings" -> json("[$settings]")
            "checkins" -> json(if (call.method == "GET") checkins else "[]")
            "process-checkin-response" -> onRespond(call)
            else -> json("[]")
        }
    }
    private val background = mockk<BackgroundReporting>(relaxed = true)
    private val storage = mockk<net.dailyok.android.util.SecureStorage>(relaxed = true) {
        every { load(any()) } returns null
    }
    private val contacts = UrgentContacts(FamilyService(backend.client, ApiService(backend.client)), storage)
    private val pending = MutableStateFlow(0)
    private val checkInService = CheckInService(backend.client, ApiService(backend.client))
    private val offline = mockk<OfflineCheckInService>(relaxed = true) {
        every { isOffline } returns MutableStateFlow(false)
        every { hasNetworkConnectivity() } returns true
        every { pendingOfflineCount } returns pending
        coEvery { hasQueuedToday(any(), any()) } returns false
        coEvery { performCheckIn(any(), any(), any(), any(), any(), any()) } coAnswers {
            checkInService.checkIn(arg(0), arg(1), arg(2), arg(3), arg(4), slotKey = arg(5))
            true
        }
    }

    @get:Rule
    val main = MainThreadRule()

    private fun settingsJson(schedule: String = """"schedule_type":"daily"""", timezone: String = "UTC") = """
        {"id":"s","family_member_id":"m","checkin_time":"09:00:00","timezone":"$timezone","grace_period_minutes":30,
         "reminder_interval_minutes":15,"escalation_enabled":true,"mood_tracking_enabled":true,
         "sms_escalation_enabled":false,"is_active":true,"location_tracking_enabled":false,
         "geofence_radius_meters":500,"location_alert_enabled":false,"receiver_mode":"standard",
         "schedule_paused":false,$schedule}"""

    private fun startViewModel() =
        main.own(ReceiverViewModel(backend.client, checkInService, offline, mockk(relaxed = true), background, contacts))

    private fun viewModel() = startViewModel()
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
    fun `a late I'm OK answers the window that asked, not the closest one`() {
        val days = listOf("mon", "tue", "wed", "thu", "fri", "sat", "sun")
        val times = days.joinToString(",") { """"$it":["04:00","12:00","23:00"]""" }
        settings = settingsJson(""""schedule_type":"custom","custom_schedule":{"multiTimes":{$times}}""", noonZone)
        requests = requestAt(hoursAgo(8), status = "missed", slot = "04:00")
        val viewModel = viewModel()

        viewModel.checkIn()
        viewModel.await { it.hasCheckedInToday }

        // As 12:00, it would stop the server from asking at 12:00.
        assertEquals("04:00", sent().single()["slot_key"]?.jsonPrimitive?.content)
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
        runBlocking { yield() } // The view model sees it queued.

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

    // -- A second window the same day --

    private fun checkInAt(at: Instant, type: String = "ok") = """[{"id":"c1","receiver_id":"r1","family_id":"f1",
        "source":"app","response_type":"$type","checked_in_at":"$at"}]"""

    private fun requestAt(at: Instant, status: String = "pending", slot: String? = "20:00") = """[{"id":"q1",
        "family_id":"f1","receiver_id":"r1","requested_by":"o1","type":"scheduled","status":"$status",
        "created_at":"$at","escalation_step":0,"slot_key":${slot?.let { "\"$it\"" }}}]"""

    /** Noon-ish in [noonZone], so an hour or two either way is still today. */
    private fun hoursAgo(hours: Long) = Instant.now().minusSeconds(hours * 3600)

    @Test
    fun `the next window brings the I'm OK button back`() {
        settings = settingsJson(timezone = noonZone)
        checkins = checkInAt(hoursAgo(3))
        requests = requestAt(hoursAgo(1))
        val viewModel = viewModel()

        assertFalse("the family is waiting", viewModel.uiState.value.hasCheckedInToday)
        assertEquals("q1", viewModel.uiState.value.pendingRequestId)

        viewModel.checkIn()
        assertTrue(viewModel.await { it.hasCheckedInToday }.hasCheckedInToday)
    }

    @Test
    fun `a window already marked missed can still be answered`() {
        settings = settingsJson(timezone = noonZone)
        checkins = checkInAt(hoursAgo(3))
        requests = requestAt(hoursAgo(2), status = "missed")

        assertFalse(viewModel().uiState.value.hasCheckedInToday)
    }

    @Test
    fun `a request older than the answer does not ask again`() {
        settings = settingsJson(timezone = noonZone)
        checkins = checkInAt(hoursAgo(1), type = "need_help")
        requests = requestAt(hoursAgo(2))
        val state = viewModel().uiState.value

        assertTrue(state.hasCheckedInToday)
        assertEquals(CheckInResponseType.NeedHelp, state.urgentResponse)
    }

    @Test
    fun `a missed day-level request does not ask again after a check-in`() {
        // The server would answer with the earlier check-in and leave the
        // request missed, so the button would never go away.
        settings = settingsJson(timezone = noonZone)
        checkins = checkInAt(hoursAgo(3))
        requests = requestAt(hoursAgo(2), status = "missed", slot = null)

        assertTrue(viewModel().uiState.value.hasCheckedInToday)
    }

    @Test
    fun `coming back to the app asks for the window that opened meanwhile`() {
        settings = settingsJson(timezone = noonZone)
        checkins = checkInAt(hoursAgo(3))
        val viewModel = viewModel()
        assertTrue(viewModel.uiState.value.hasCheckedInToday)

        requests = requestAt(hoursAgo(1))
        viewModel.comeBack()

        val state = viewModel.await { !it.hasCheckedInToday }
        assertFalse("no spinner over the button", state.isLoading)
        assertEquals("q1", state.pendingRequestId)
    }

    @Test
    fun `coming back offline keeps today's check-in but not yesterday's`() {
        settings = settingsJson(timezone = noonZone)
        checkins = checkInAt(hoursAgo(3))
        val today = viewModel()
        serverDown = true
        today.comeBack()
        today.comeBack()
        assertTrue(today.uiState.value.hasCheckedInToday)
        assertNull(today.uiState.value.errorMessage)

        serverDown = false
        checkins = "[]"
        // An answer from this session, 24 hours old: the app stayed open overnight.
        val yesterday = viewModel()
        val row = checkInAt(hoursAgo(24))
        onRespond = { json("""{"success":true,"alerted":true,"checkin":${row.removeSurrounding("[", "]")}}""") }
        yesterday.sendUrgentRequest(UrgentKind.CallMe)
        yesterday.await { it.hasCheckedInToday }
        serverDown = true
        yesterday.comeBack()

        yesterday.await { !it.hasCheckedInToday }
        assertNull(yesterday.uiState.value.lastCheckIn)
    }

    @Test
    fun `a reload that began before the tap does not undo it`() {
        settings = settingsJson(timezone = noonZone)
        requests = requestAt(hoursAgo(1))
        val viewModel = viewModel()
        val gate = CompletableDeferred<Unit>()
        holdRequests = gate

        viewModel.comeBack()
        waitUntil { backend.callsTo("checkin_requests").size == 2 }
        checkins = checkInAt(Instant.now())
        viewModel.checkIn()
        viewModel.await { it.hasCheckedInToday }
        // The next reload starts only once this one is over, and is held in turn.
        holdRequests = CompletableDeferred()
        gate.complete(Unit)
        viewModel.comeBack()

        assertTrue(viewModel.uiState.value.hasCheckedInToday)
        assertNotNull(viewModel.uiState.value.lastCheckIn)
    }

    private fun waitUntil(done: () -> Boolean) = runBlocking { withTimeout(10_000) { while (!done()) delay(5) } }

    /** Reload, once the load before it is over: a reload during a load is skipped. */
    private fun ReceiverViewModel.comeBack() {
        val before = backend.callsTo("family_members").size
        waitUntil {
            refresh()
            backend.callsTo("family_members").size > before
        }
    }

    // -- Urgent requests --

    private val checkedIn = """[{"id":"c1","receiver_id":"r1","family_id":"f1","source":"app","response_type":"ok",
        "checked_in_at":"${Instant.now()}"}]"""
    private val helpRow = """{"id":"c2","receiver_id":"r1","family_id":"f1","source":"app","response_type":"need_help",
        "kid_response_type":"sos","checked_in_at":"${Instant.now()}"}"""

    private fun ReceiverViewModel.sos(): UrgentState {
        selectKidResponse("sos")
        submitKidResponse()
        return await { it.urgent !is UrgentState.Idle && it.urgent !is UrgentState.Sending }.urgent
    }

    @Test
    fun `an SOS after today's check-in goes to the server that alerts the family`() {
        checkins = checkedIn
        onRespond = { json("""{"success":true,"alerted":true,"checkin":$helpRow}""") }
        val viewModel = viewModel()
        assertTrue(viewModel.uiState.value.hasCheckedInToday)

        assertEquals(UrgentState.Sent(UrgentKind.NeedHelp), viewModel.sos())

        val body = sent().single()
        assertEquals("need_help", body["response_type"]?.jsonPrimitive?.content)
        assertEquals("sos", body["kid_response_type"]?.jsonPrimitive?.content)
        assertEquals("f1", body["family_id"]?.jsonPrimitive?.content)
        assertTrue("no quiet write to the row", backend.callsTo("checkins").none { it.method != "GET" })
        assertEquals(CheckInResponseType.NeedHelp, viewModel.uiState.value.urgentResponse)
    }

    @Test
    fun `only a confirmed alert is shown as sent`() {
        checkins = checkedIn
        fun outcome(answer: suspend MockRequestHandleScope.() -> HttpResponseData): UrgentState {
            onRespond = { answer() }
            return viewModel().sos()
        }
        fun notSent(failure: UrgentFailure) = UrgentState.NotSent(UrgentKind.NeedHelp, failure)

        assertEquals(notSent(UrgentFailure.NobodyReached), outcome { json("""{"alerted":false,"checkin":$helpRow}""") })
        assertEquals(notSent(UrgentFailure.Unconfirmed), outcome { json("""{"success":true}""") })
        assertEquals(notSent(UrgentFailure.Failed), outcome { json("""{"alerted":false}""", 503) })
        assertEquals(notSent(UrgentFailure.Failed), outcome { json("""{"error":"no"}""", 403) })
        assertEquals(notSent(UrgentFailure.Unconfirmed), outcome { throw java.io.IOException("Connection reset") })
        // Delivered, even if this build can't read the row that came back.
        assertEquals(UrgentState.Sent(UrgentKind.NeedHelp), outcome { json("""{"alerted":true,"checkin":{"id":5}}""") })
    }

    @Test
    fun `offline, an SOS is reported as not sent and is not queued`() {
        checkins = checkedIn
        every { offline.hasNetworkConnectivity() } returns false
        onRespond = { throw java.io.IOException("Network is unreachable") }
        val viewModel = viewModel()

        assertEquals(UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.Offline), viewModel.sos())

        assertEquals("one try", 1, sent().size)
        coVerify(exactly = 0) { offline.performCheckIn(any(), any(), any(), any(), any(), any()) }
    }

    @Test
    fun `a 503 is retried, and Try again repeats the same request`() {
        checkins = checkedIn
        onRespond = { json("""{"alerted":false}""", 503) }
        val viewModel = viewModel()
        viewModel.sos()
        assertEquals(3, sent().size)

        onRespond = { json("""{"alerted":true}""") }
        viewModel.retryUrgentRequest()
        viewModel.await { it.urgent is UrgentState.Sent }

        assertEquals("sos", sent().last()["kid_response_type"]?.jsonPrimitive?.content)
    }

    private fun ReceiverViewModel.ask(kind: UrgentKind): UrgentState {
        sendUrgentRequest(kind)
        return await { it.urgent !is UrgentState.Idle && it.urgent !is UrgentState.Sending }.urgent
    }

    @Test
    fun `asking for a call before today's check-in reaches the family`() {
        onRespond = { json("""{"success":true,"alerted":true}""") }
        val viewModel = viewModel()

        assertEquals(UrgentState.Sent(UrgentKind.CallMe), viewModel.ask(UrgentKind.CallMe))

        assertEquals("call_me", sent().single()["response_type"]?.jsonPrimitive?.content)
        assertFalse("it is not an I'm OK", viewModel.uiState.value.hasCheckedInToday)
    }

    @Test
    fun `help asked for while the screen loads is still sent`() {
        onRespond = { json("""{"success":true,"alerted":true}""") }
        checkins = checkedIn
        val gate = CompletableDeferred<Unit>()
        holdRequests = gate
        val viewModel = startViewModel()

        assertEquals(UrgentState.Sent(UrgentKind.NeedHelp), viewModel.ask(UrgentKind.NeedHelp))
        assertEquals("f1", sent().single()["family_id"]?.jsonPrimitive?.content)

        gate.complete(Unit)
        assertTrue("the rest of the screen loads too", viewModel.await { it.hasCheckedInToday }.hasCheckedInToday)
    }

    @Test
    fun `help asked for after loading failed is sent once there is a connection`() {
        onRespond = { json("""{"success":true,"alerted":true}""") }
        serverDown = true
        val viewModel = viewModel()
        assertNotNull(viewModel.uiState.value.errorMessage)

        assertEquals(UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.Failed), viewModel.ask(UrgentKind.NeedHelp))
        every { offline.hasNetworkConnectivity() } returns false
        viewModel.dismissUrgentResult()
        assertEquals(UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.Offline), viewModel.ask(UrgentKind.NeedHelp))
        assertTrue(sent().isEmpty())

        serverDown = false
        viewModel.dismissUrgentResult()
        assertEquals(UrgentState.Sent(UrgentKind.NeedHelp), viewModel.ask(UrgentKind.NeedHelp))
    }

    @Test
    fun `a sent result is put away before asking again, an unsent one is not`() {
        onRespond = { json("""{"success":true,"alerted":true}""") }
        val viewModel = viewModel()
        viewModel.ask(UrgentKind.CallMe)

        viewModel.refresh()
        assertTrue("just sent", viewModel.uiState.value.urgent is UrgentState.Sent)
        viewModel.clearSentRequest()
        assertEquals(UrgentState.Idle, viewModel.uiState.value.urgent)

        onRespond = { json("""{"alerted":false}""", 403) }
        val failed = viewModel.ask(UrgentKind.CallMe)
        viewModel.clearSentRequest()
        assertEquals(failed, viewModel.uiState.value.urgent)
    }

    @Test
    fun `the family's number is there to call`() {
        assertNull("no number known", viewModel().uiState.value.urgentContact)

        every { storage.load("urgent_contact_r1") } returns """{"name":"Sam","phone":"+12125550100"}"""
        serverDown = true
        assertEquals("Sam", viewModel().uiState.value.urgentContact?.name)
    }

    @Test
    fun `an ordinary kid reply does not alert anyone`() {
        checkins = checkedIn
        val viewModel = viewModel()

        viewModel.selectKidResponse("can_stay_longer")
        viewModel.submitKidResponse()
        viewModel.await { it.lastCheckIn?.kidResponseType == "can_stay_longer" }

        assertTrue(sent().isEmpty())
        assertEquals(UrgentState.Idle, viewModel.uiState.value.urgent)
    }

    @Test
    fun `loading the receiver's settings decides on location reports`() {
        settings = settings.replace(""""location_tracking_enabled":false""", """"location_tracking_enabled":true""")
        viewModel()

        verify { background.onReceiverSettings("f1", true) }
    }

    private companion object {
        const val MEMBER = """[{"id":"m","family_id":"f1","user_id":"r1","role":"receiver","status":"active",
            "invited_at":"2026-01-01T00:00:00Z","joined_at":"2026-01-01T00:00:00Z"}]"""
    }
}
