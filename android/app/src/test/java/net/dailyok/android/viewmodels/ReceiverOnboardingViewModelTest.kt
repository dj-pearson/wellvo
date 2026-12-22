package net.dailyok.android.viewmodels

import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import net.dailyok.android.network.ApiService
import net.dailyok.android.services.FamilyService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.testing.MainThreadRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Redeeming an invite token, and what the person is told about it. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReceiverOnboardingViewModelTest {

    private val token = "0123456789abcdef".repeat(4)
    private var role = "receiver"
    private val membership get() =
        """[{"id":"m1","family_id":"f1","user_id":"receiver-1","role":"$role","status":"active","created_at":"2026-01-01T00:00:00Z"}]"""

    private var member = false
    private var inviteStatus = 400
    private val backend = FakeBackend { call ->
        when (call.function) {
            "invite-receiver" -> json("""{"success":true,"family_id":"f1","role":"$role","owner_name":"Sam"}""".takeIf { inviteStatus == 200 }
                ?: """{"error":"This invite link is invalid or has expired"}""", inviteStatus)
            "family_members" -> json(if (member) membership else "[]")
            else -> json("[]")
        }
    }
    private val viewModel by lazy {
        main.own(ReceiverOnboardingViewModel(backend.client, FamilyService(backend.client, ApiService(backend.client))))
    }

    @get:Rule
    val main = MainThreadRule()

    private fun settled() = runBlocking {
        withTimeout(10_000) { viewModel.uiState.first { !it.isLoading && backend.callsTo("invite-receiver").isNotEmpty() } }
    }

    /**
     * Signing in with the invited phone number joins them before the link's token is
     * tried, and an answer can be lost on the way back. Both use the token up.
     */
    @Test
    fun `a token already used to join this person is not a failure`() {
        member = true
        viewModel.acceptInvite(token)

        assertFalse(settled().joinFailed)
    }

    @Test
    fun `an expired invite is a failure for someone with no family`() {
        viewModel.acceptInvite(token)
        assertTrue(settled().joinFailed)
    }

    /** By the link, or already joined by phone number (no token). */
    @Test
    fun `someone invited to get alerts is not told to check in`() {
        role = "viewer"
        inviteStatus = 200
        member = true
        viewModel.acceptInvite(token)
        assertTrue(settled().isViewer)
    }

    @Test
    fun `after a phone number match the membership says who gets alerts`() {
        member = true
        for (joinedAs in listOf("viewer", "receiver")) {
            role = joinedAs
            val matched = main.own(ReceiverOnboardingViewModel(backend.client, FamilyService(backend.client, ApiService(backend.client))))
            val before = backend.callsTo("family_members").size
            matched.loadReceiverSettings()
            runBlocking {
                // For a receiver the last state equals the first, so the flow may not emit again.
                withTimeout(10_000) {
                    while (matched.uiState.value.isLoading || backend.callsTo("family_members").size <= before) delay(10)
                }
            }
            assertEquals(joinedAs, joinedAs == "viewer", matched.uiState.value.isViewer)
        }
    }

    @Test
    fun `turning the phone does not redeem the invite again`() {
        inviteStatus = 200
        viewModel.acceptInvite(token)
        assertEquals("Sam", settled().ownerName)

        inviteStatus = 400
        viewModel.acceptInvite(token)

        assertFalse(settled().joinFailed)
        assertEquals(1, backend.callsTo("invite-receiver").size)
    }
}
