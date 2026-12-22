package net.dailyok.android.ui

import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import io.mockk.every
import io.mockk.mockk
import net.dailyok.android.data.models.AppUser
import net.dailyok.android.network.ApiService
import net.dailyok.android.services.AuthService
import net.dailyok.android.services.WatchOverService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.ui.navigation.AuthState
import net.dailyok.android.ui.navigation.NotificationContext
import net.dailyok.android.ui.navigation.UserRole
import net.dailyok.android.ui.screens.watchover.WatchOverHost
import net.dailyok.android.ui.screens.watchover.WatchOverSettings
import net.dailyok.android.viewmodels.AcceptInviteState
import net.dailyok.android.viewmodels.AcceptInviteViewModel
import net.dailyok.android.viewmodels.WatchOverState
import net.dailyok.android.viewmodels.WatchOverViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import net.dailyok.android.data.models.UserRole as ModelRole

/** Someone with a home opens an invite, enters a code, or taps an alert. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class WatchOverHostTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    private val token = "ab".repeat(32)
    private val me = AppUser(id = "me", displayName = "Me", role = ModelRole.Receiver, timezone = "UTC", createdAt = "", updatedAt = "")

    private var peopleStatus = 200
    private var signedInAs: String? = "me"
    private fun user(id: String, name: String, phone: String) =
        """{"id":"$id","display_name":"$name","phone":"$phone","role":"receiver","timezone":"UTC","created_at":"","updated_at":""}"""

    // Two families: Mom checks in to one, Sol checks in for himself in the other.
    private val backend = FakeBackend("me") { call ->
        val query = call.request.url.parameters
        when (call.function) {
            "preview-invite" -> json("""{"role":"viewer","owner_name":"Sam","checkin_time":null}""")
            "invite-receiver", "redeem-code" -> json("""{"success":true,"family_id":"a","role":"viewer","checkin_time":null}""")
            "family_members" ->
                if (query["select"]?.contains("users") == true) json(
                    """[{"id":"1","family_id":"a","user_id":"mom","role":"receiver","status":"active","users":${user("mom", "Mom", "+15005550120")}},
                        {"id":"2","family_id":"s","user_id":"sol","role":"owner","status":"active","users":${user("sol", "Sol", "+15005550121")}}]"""
                ) else json(if (peopleStatus == 200) """[{"family_id":"a"},{"family_id":"s"}]""" else """{"message":"down"}""", peopleStatus)
            "families" -> json(
                """[{"id":"a","name":"Sam's family","owner_id":"sam","mode":"family","subscription_tier":"free","subscription_status":"active","max_receivers":1,"max_viewers":1,"created_at":""},
                    {"id":"s","name":"Just Sol","owner_id":"sol","mode":"solo","subscription_tier":"free","subscription_status":"active","max_receivers":1,"max_viewers":1,"created_at":""}]"""
            )
            else -> json("[]")
        }
    }

    private var role by mutableStateOf<UserRole?>(null)
    private var auth by mutableStateOf<AuthState>(AuthState.Authenticated(me))
    private var invite by mutableStateOf<String?>(null)
    private var tapped by mutableStateOf<NotificationContext?>(null)
    private var joins = 0
    private lateinit var acceptInvite: AcceptInviteViewModel
    private lateinit var watchOver: WatchOverViewModel

    private fun start() {
        // Otherwise the system question after joining waits for an answer nobody gives.
        shadowOf(ApplicationProvider.getApplicationContext<android.app.Application>())
            .grantPermissions(android.Manifest.permission.POST_NOTIFICATIONS)
        val api = ApiService(backend.client)
        val authService = mockk<AuthService>(relaxed = true) { every { currentUserId() } answers { signedInAs } }
        acceptInvite = AcceptInviteViewModel(api)
        watchOver = WatchOverViewModel(WatchOverService(backend.client, api, authService))
        compose.setContent {
            WatchOverHost(
                authState = auth, role = role, hasNoFamily = false,
                inviteToken = invite, onInviteHandled = { invite = null },
                notification = tapped, onNotificationHandled = { tapped = null },
                onJoined = { joins++ }, acceptInvite = acceptInvite, watchOver = watchOver
            ) {
                TextButton(onClick = {}) { Text("My home") }
                WatchOverSettings()
            }
        }
        compose.waitForIdle()
    }

    private fun waitFor(text: String) =
        compose.waitUntil(15_000) { compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty() }

    @Test
    fun `an invite link waits for the home, asks, joins, and leaves the home in place`() {
        invite = token
        start()
        assertTrue("nothing is looked up before the home is known", backend.calls.isEmpty())
        role = UserRole.Receiver

        waitFor("Sam invited you to get alerts")
        assertNull("taken over from the join screens", invite)
        assertEquals(listOf("preview-invite"), backend.calls.map { it.function })

        compose.onNodeWithText("Accept").performClick()
        waitFor("You're connected!")
        assertEquals(1, backend.callsTo("invite-receiver").size)
        assertEquals(1, joins)
        compose.onNodeWithText("Done").performClick()
        compose.onNodeWithText("My home").assertIsDisplayed()
        assertEquals(UserRole.Receiver, role)
    }

    @Test
    fun `not now closes the question without joining`() {
        invite = token
        role = UserRole.Owner
        start()
        waitFor("Not now")
        compose.onNodeWithText("Not now").performClick()
        compose.waitForIdle()
        assertEquals(0, compose.onAllNodesWithText("Accept").fetchSemanticsNodes().size)
        assertEquals(listOf("preview-invite"), backend.calls.map { it.function })
    }

    @Test
    fun `a code can be entered from settings`() {
        role = UserRole.Viewer
        start()
        compose.onNodeWithText("Enter an invite code").performClick()
        // Under Robolectric a text field in any dialog never counts as idle, so the compose
        // rule can't touch this one. The typing goes to the view model instead.
        assertEquals(AcceptInviteState.EnterCode(), acceptInvite.state.value)
        acceptInvite.updateCode("123456")
        acceptInvite.submitCode()
        val deadline = System.currentTimeMillis() + 15_000
        while (acceptInvite.state.value !is AcceptInviteState.Ask && System.currentTimeMillis() < deadline) {
            shadowOf(android.os.Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
        waitFor("Sam invited you to get alerts")
        compose.onNodeWithText("Accept").performClick()
        waitFor("You're connected!")
        assertEquals(1, backend.callsTo("redeem-code").size)
    }

    @Test
    fun `settings lists everyone they watch over, with a way to call`() {
        role = UserRole.Receiver
        start()
        compose.onNodeWithText("Who you watch over").performClick()
        waitFor("Call Mom")
        compose.onNodeWithText("Sam's family").assertIsDisplayed()
        compose.onNodeWithText("Call Sol").performClick()
        val dialled = shadowOf(ApplicationProvider.getApplicationContext<android.app.Application>()).nextStartedActivity
        assertEquals("tel:+15005550121", android.net.Uri.decode(dialled.dataString))
        assertTrue(backend.calls.none { it.method != "GET" })
    }

    @Test
    fun `an alert opens the person it is about, first and marked`() {
        tapped = NotificationContext("URGENT_ALERT", receiverId = "sol")
        start()
        assertTrue("it waits for the home", tapped != null)
        role = UserRole.Owner
        waitFor("You got an alert about")
        assertNull(tapped)
        fun top(text: String) = compose.onNodeWithText(text).fetchSemanticsNode().boundsInRoot.top
        assertTrue(top("You got an alert about") < top("Sol") && top("Call Sol") < top("Mom"))
        assertEquals(1, compose.onAllNodesWithText("You got an alert about").fetchSemanticsNodes().size)
    }

    @Test
    fun `an alert about someone in their own family leaves the home alone`() {
        tapped = NotificationContext("URGENT_ALERT", receiverId = "someone-of-mine")
        role = UserRole.Owner
        start()
        compose.waitUntil(15_000) {
            compose.waitForIdle() // runs the main thread, where each answer is handled
            backend.calls.count { it.function == "family_members" } == 2 && watchOver.state.value == WatchOverState()
        }
        assertNull(tapped)
        assertEquals(0, compose.onAllNodesWithText("Call Mom").fetchSemanticsNodes().size)
    }

    @Test
    fun `when the list can't be loaded an alert says so instead of nothing`() {
        peopleStatus = 400
        tapped = NotificationContext("LOCATION_ALERT", receiverId = "mom")
        role = UserRole.Receiver
        start()
        waitFor("Try again")
        peopleStatus = 200
        compose.onNodeWithText("Try again").performClick()
        waitFor("You got an alert about")
        compose.onNodeWithText("Call Mom").assertIsDisplayed()
    }

    @Test
    fun `an owner is told when an alert from a family they watch can't be loaded`() {
        peopleStatus = 400
        tapped = NotificationContext("LOCATION_ALERT", receiverId = "mom", forViewer = true)
        role = UserRole.Owner
        start()
        waitFor("Try again")
    }

    @Test
    fun `a session that can't be loaded isn't shown as nobody to watch over`() {
        signedInAs = null
        tapped = NotificationContext("URGENT_ALERT", receiverId = "mom")
        role = UserRole.Receiver
        start()
        waitFor("Try again")
        signedInAs = "me"
        compose.onNodeWithText("Try again").performClick()
        waitFor("Call Mom")
    }

    @Test
    fun `signing out closes an open question`() {
        invite = token
        role = UserRole.Viewer
        start()
        waitFor("Accept")
        auth = AuthState.Unauthenticated
        compose.waitForIdle()
        assertEquals(0, compose.onAllNodesWithText("Accept").fetchSemanticsNodes().size)
    }
}
