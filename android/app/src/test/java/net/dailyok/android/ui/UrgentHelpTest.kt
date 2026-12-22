package net.dailyok.android.ui

import android.app.Application
import android.content.Intent
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.unit.Density
import androidx.test.core.app.ApplicationProvider
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.flow.MutableStateFlow
import net.dailyok.android.data.models.UrgentContact
import net.dailyok.android.data.models.UrgentFailure
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.ui.screens.receiver.ReceiverHomeScreen
import net.dailyok.android.ui.screens.receiver.UrgentHelpContent
import net.dailyok.android.viewmodels.AuthUiState
import net.dailyok.android.viewmodels.AuthViewModel
import net.dailyok.android.viewmodels.ReceiverUiState
import net.dailyok.android.viewmodels.ReceiverViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** The receiver's "I need help" button, and the sheet it opens. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class UrgentHelpTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    private val app = shadowOf(ApplicationProvider.getApplicationContext<Application>())
    private val state = MutableStateFlow(ReceiverUiState(isLoading = false))
    private val sam = UrgentContact("Sam", "+1 (212) 555-0100")
    private val viewModel = mockk<ReceiverViewModel>(relaxed = true) {
        every { uiState } returns state
        every { isOffline } returns MutableStateFlow(false)
        every { pendingOfflineCount } returns MutableStateFlow(0)
    }

    private val auth = mockk<AuthViewModel>(relaxed = true) { every { uiState } returns MutableStateFlow(AuthUiState()) }

    private fun show(fontScale: Float = 1f) = compose.setContent {
        val density = LocalDensity.current
        CompositionLocalProvider(LocalDensity provides Density(density.density, fontScale)) {
            ReceiverHomeScreen(viewModel = viewModel, authViewModel = auth)
        }
    }

    private fun open() {
        compose.onNodeWithText("I need help").performClick()
        compose.waitForIdle()
    }

    /**
     * Press something in the sheet through its click action. Robolectric does not
     * deliver touches to a ModalBottomSheet, not even a plain one with one button;
     * the touch test below puts the same content on the screen itself.
     */
    private fun press(text: String) {
        compose.onNodeWithText(text).assertIsEnabled().performSemanticsAction(SemanticsActions.OnClick)
        compose.waitForIdle()
    }

    private fun set(next: ReceiverUiState) {
        state.value = next
        compose.waitForIdle()
    }

    private fun dialled(): String? = app.nextStartedActivity?.also { assertEquals(Intent.ACTION_DIAL, it.action) }?.dataString

    @Test
    fun `the button is there before and after check-in, in every mode, and when loading fails`() {
        show()
        for (kid in listOf(false, true)) {
            listOf(
                ReceiverUiState(isLoading = false, isKidMode = kid),
                ReceiverUiState(isLoading = false, isKidMode = kid, hasCheckedInToday = true),
                ReceiverUiState(isLoading = false, isKidMode = kid, hasCheckedInToday = true, showMoodSelector = true),
                ReceiverUiState(isLoading = false, isKidMode = kid, hasCheckedInToday = true, showKidResponseButtons = true),
                ReceiverUiState(isLoading = false, isKidMode = kid, hasCheckedInToday = true, checkInSavedOffline = true),
                ReceiverUiState(isLoading = true, isKidMode = kid),
                ReceiverUiState(isLoading = false, isKidMode = kid, errorMessage = "Failed to load")
            ).forEach {
                set(it)
                compose.onNodeWithText("I need help").assertIsDisplayed().assertHasClickAction()
            }
        }
    }

    @Test
    fun `it is well away from I'm OK`() {
        show()
        val ok = compose.onNodeWithText("I'm OK").getUnclippedBoundsInRoot()
        val help = compose.onNodeWithText("I need help").getUnclippedBoundsInRoot()
        assertTrue("$ok then $help", (help.top - ok.bottom).value >= 48)
    }

    @Test
    fun `tapping it sends nothing until a choice is made`() {
        show()
        open()

        compose.onNodeWithText("What do you need?").assertIsDisplayed()
        compose.onNodeWithText("Daily OK is not an emergency service. In an emergency, call 911.").assertIsDisplayed()
        verify(exactly = 0) { viewModel.sendUrgentRequest(any(), any()) }

        press("Call me")
        verify(exactly = 1) { viewModel.sendUrgentRequest(UrgentKind.CallMe, null) }
        press("Tell your family you need help now.")
        verify(exactly = 1) { viewModel.sendUrgentRequest(UrgentKind.NeedHelp, null) }
    }

    @Test
    fun `an unsent request offers a retry, the family's number and 911`() {
        show()
        open()
        set(state.value.copy(urgent = UrgentState.Sending(UrgentKind.NeedHelp), urgentContact = sam))
        compose.onNodeWithText("Telling your family...").assertIsDisplayed()
        compose.onAllNodesWithText("Sent to your family").assertCountEquals(0)

        set(state.value.copy(urgent = UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.Offline)))

        compose.onNodeWithText("Not sent").assertIsDisplayed()
        compose.onNodeWithText("has not reached anyone yet", substring = true).assertIsDisplayed()
        press("Try again")
        verify { viewModel.retryUrgentRequest() }
        press("Call Sam")
        assertEquals("tel:%2B12125550100", dialled())
        press("Call 911")
        assertEquals("tel:911", dialled())
        press("Ask for something else")
        verify { viewModel.dismissUrgentResult() }
    }

    @Test
    fun `the choices and the way out answer to touch`() {
        val sent = mutableListOf<UrgentKind>()
        val pressed = mutableListOf<String>()
        var urgent by mutableStateOf<UrgentState>(UrgentState.Idle)
        compose.setContent {
            UrgentHelpContent(urgent, sam, { sent += it }, { pressed += "retry" }, { pressed += "reset" }, { pressed += "close" })
        }
        fun touch(text: String) = compose.onNodeWithText(text).performScrollTo().performClick()

        touch("Call me")
        touch("I need help")
        touch("Close")
        urgent = UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.NobodyReached)
        touch("Try again")
        touch("Ask for something else")
        touch("Call Sam")
        compose.waitForIdle()

        assertEquals(listOf(UrgentKind.CallMe, UrgentKind.NeedHelp), sent)
        assertEquals(listOf("close", "retry", "reset"), pressed)
        assertEquals("tel:%2B12125550100", dialled())
    }

    @Test
    fun `a sent request says so, with no retry`() {
        show()
        open()
        set(state.value.copy(urgent = UrgentState.Sent(UrgentKind.CallMe)))

        compose.onNodeWithText("Sent to your family").assertIsDisplayed()
        compose.onNodeWithText("Daily OK doesn't have a phone number for your family.", substring = true).assertExists()
        compose.onAllNodesWithText("Try again").assertCountEquals(0)
        press("Done")
        compose.onAllNodesWithText("Done").assertCountEquals(0)
    }

    @Test
    fun `a device that cannot call says so`() {
        app.checkActivities(true)
        show()
        open()

        press("Call 911")

        compose.onNodeWithText("This device can't make phone calls. Please use a phone.").assertExists()
        assertNull(app.nextStartedActivity)
    }

    @Test
    @Config(qualifiers = "w320dp-h480dp-mdpi")
    fun `it all stays reachable on a small phone at double text size`() {
        set(state.value.copy(urgent = UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.Failed), urgentContact = sam))
        show(fontScale = 2f)

        compose.onNodeWithText("I need help").assertIsDisplayed()
        compose.onNodeWithText("Call Sam").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("I'm OK").performScrollTo().assertIsDisplayed()
    }

    @Test
    fun `a receiver can delete their account, after confirming`() {
        show()
        compose.onNodeWithContentDescription("More options").performClick()
        compose.onNodeWithText("Delete account").performClick()
        verify(exactly = 0) { auth.deleteAccount() }

        compose.onNodeWithText("Delete my account").performClick()
        verify(exactly = 1) { auth.deleteAccount() }
    }
}
