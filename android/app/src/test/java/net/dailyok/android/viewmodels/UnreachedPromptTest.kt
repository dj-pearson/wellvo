package net.dailyok.android.viewmodels

import io.mockk.mockk
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import net.dailyok.android.data.models.PromptDelivery
import net.dailyok.android.data.models.UnreachedPrompt
import net.dailyok.android.network.ApiService
import net.dailyok.android.services.CheckInService
import net.dailyok.android.services.FamilyService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.testing.MainThreadRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** TOP-023: "check on them now" says when it reached nobody. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class UnreachedPromptTest {

    private var answer = ""
    private var usersDown = false
    private val mom = """{"id":"r1","phone":"+12125550100","display_name":"Mom","role":"receiver","timezone":"UTC",
        "created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z"}"""
    private val backend = FakeBackend(userId = "o1") { call ->
        when (call.function) {
            "on-demand-checkin" -> json(answer)
            "users" -> if (usersDown) json("""{"message":"starting up"}""", 503) else json("[$mom]")
            "families" -> json(
                """[{"id":"f1","name":"Test","owner_id":"o1","subscription_tier":"free","subscription_status":"active",
                    "max_receivers":2,"max_viewers":1,"created_at":"2026-01-01T00:00:00Z"}]"""
            )
            "family_members" -> json(
                """[{"id":"m1","family_id":"f1","user_id":"r1","role":"receiver","status":"active","users":$mom}]"""
            )
            else -> json("[]")
        }
    }
    private val service = CheckInService(backend.client, ApiService(backend.client))

    @get:Rule
    val main = MainThreadRule()

    private val today = """{"success":true,"request_id":"q1"}"""
    private val reached = """{"success":true,"request_id":"q1","device_reached":true}"""
    private val noPhone = """{"success":true,"request_id":"q1","device_reached":false}"""
    private val noText = """{"success":true,"request_id":"q1","device_reached":false,"channel":"sms"}"""

    @Test
    fun `only an answer that says so means nobody was reached`() {
        fun read(body: String) = CheckInService.parsePromptDelivery(body)

        assertEquals(PromptDelivery.PhoneNotReached, read(noPhone))
        assertEquals(PromptDelivery.TextNotSent, read(noText))
        listOf(
            today, reached, """{"success":true,"device_reached":true,"channel":"sms"}""",
            """{"success":true,"device_reached":null}""", """{"device_reached":{}}""", "", "[]", "not json"
        ).forEach { assertEquals(it, PromptDelivery.Sent, read(it)) }
    }

    private fun dashboard(body: String): DashboardViewModel = runBlocking {
        answer = body
        val viewModel = main.own(
            DashboardViewModel(backend.client, service, FamilyService(backend.client, ApiService(backend.client)), mockk(relaxed = true))
        )
        withTimeout(10_000) {
            viewModel.loadDashboard("o1")
            viewModel.receiverCards.first { it.isNotEmpty() }
            viewModel.isLoading.first { !it }
            viewModel.sendOnDemandCheckIn("r1")
            viewModel.cooldownUntil.first { "r1" in it }
        }
        viewModel
    }

    @Test
    fun `the dashboard says who was not reached, with a number to call`() {
        for ((body, delivery) in listOf(noPhone to PromptDelivery.PhoneNotReached, noText to PromptDelivery.TextNotSent)) {
            val viewModel = dashboard(body)

            assertEquals(UnreachedPrompt("Mom", "+12125550100", delivery), viewModel.unreachedPrompt.value)
            assertNull("not also shown as sent", viewModel.successMessage.value)
            viewModel.dismissUnreachedPrompt()
            assertNull(viewModel.unreachedPrompt.value)
        }
    }

    @Test
    fun `the dashboard's wording is unchanged when the phone was reached, or the server doesn't say`() {
        for (body in listOf(today, reached)) {
            val viewModel = dashboard(body)

            assertEquals("Check-in request sent to Mom", viewModel.successMessage.value)
            assertNull(viewModel.unreachedPrompt.value)
        }
    }

    private fun settings(body: String): ReceiverSettingsViewModel = runBlocking {
        answer = body
        val viewModel = main.own(ReceiverSettingsViewModel(backend.client, service))
        withTimeout(10_000) {
            viewModel.loadForReceiver("m1", "f1", "r1")
            viewModel.sendManualCheckIn("Mom")
            combine(viewModel.successMessage, viewModel.unreachedPrompt) { sent, missed -> sent ?: missed }
                .first { it != null }
        }
        viewModel
    }

    @Test
    fun `so do the receiver's settings`() {
        assertEquals("Check-in request sent.", settings(today).successMessage.value)
        assertTrue("the number is read only when needed", backend.callsTo("users").isEmpty())

        val missed = settings(noPhone)
        assertEquals(UnreachedPrompt("Mom", "+12125550100", PromptDelivery.PhoneNotReached), missed.unreachedPrompt.value)
        assertNull(missed.successMessage.value)

        usersDown = true
        assertEquals(UnreachedPrompt("Mom", null, PromptDelivery.TextNotSent), settings(noText).unreachedPrompt.value)
    }
}
