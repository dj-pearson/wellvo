package net.dailyok.android.viewmodels

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import io.mockk.mockk

/** Saving from Android must not drop check-in windows this screen can't show. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReceiverSettingsViewModelTest {

    private var schedule = ""
    private val backend = FakeBackend { call ->
        if (call.method == "GET") json("[${settings()}]") else json("[]")
    }

    @Before
    fun setUp() = Dispatchers.setMain(Dispatchers.Unconfined)

    @After
    fun tearDown() = Dispatchers.resetMain()

    private fun settings() = """
        {"id":"s","family_member_id":"m","checkin_time":"09:00:00","timezone":"UTC","grace_period_minutes":30,
         "reminder_interval_minutes":15,"escalation_enabled":true,"mood_tracking_enabled":true,
         "sms_escalation_enabled":false,"is_active":true,"location_tracking_enabled":false,
         "geofence_radius_meters":500,"location_alert_enabled":false,"receiver_mode":"standard",
         "schedule_paused":false,"schedule_type":"custom","custom_schedule":$schedule}"""

    /** Load [stored], apply [edit], save, and return the custom_schedule sent. */
    private fun save(stored: String, edit: ReceiverSettingsViewModel.() -> Unit = {}): JsonObject = runBlocking {
        schedule = stored
        val viewModel = ReceiverSettingsViewModel(backend.client, mockk(relaxed = true))
        viewModel.loadSettings("m")
        withTimeout(10_000) {
            viewModel.settings.first { it != null }
            viewModel.isLoading.first { !it }
            viewModel.edit()
            viewModel.saveSettings()
            viewModel.successMessage.first { it != null }
        }
        backend.calls.last { it.method == "PATCH" }.json["custom_schedule"]!!.jsonObject
    }

    private fun parse(json: String) = Json.parseToJsonElement(json).jsonObject

    @Test
    fun `an unrelated save keeps every window`() {
        val stored = """{"mon":"08:00","tue":"09:00","multiTimes":{"mon":["08:00","20:00"]}}"""

        assertEquals(parse(stored), save(stored) { moodTrackingEnabled.value = false })
    }

    @Test
    fun `changing the time shown moves that window and keeps the others`() {
        val stored = """{"mon":"08:00","multiTimes":{"mon":["08:00","20:00"]}}"""

        assertEquals(
            parse("""{"mon":"09:00","multiTimes":{"mon":["09:00","20:00"]}}"""),
            save(stored) { customDayHours.value = customDayHours.value + ("mon" to 9) }
        )
    }

    @Test
    fun `turning a day off removes its windows`() {
        val stored = """{"mon":"08:00","tue":"08:00","multiTimes":{"mon":["08:00","20:00"]}}"""

        assertEquals(
            parse("""{"tue":"08:00"}"""),
            save(stored) { customDayEnabled.value = customDayEnabled.value + ("mon" to false) }
        )
    }

    @Test
    fun `one window a day is saved as before`() {
        assertEquals(parse("""{"mon":"08:00"}"""), save("""{"mon":"08:00"}"""))
    }
}
