package net.dailyok.android.ui

import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.flow.MutableStateFlow
import net.dailyok.android.data.models.CheckIn
import net.dailyok.android.data.models.CheckInResponseType
import net.dailyok.android.data.models.CheckInSource
import net.dailyok.android.data.models.UrgentFailure
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.ui.screens.receiver.ReceiverHomeScreen
import net.dailyok.android.viewmodels.ReceiverUiState
import net.dailyok.android.viewmodels.ReceiverViewModel
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What the receiver is told on the home screen after asking for help. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class UrgentStatusCardTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    private fun show(state: ReceiverUiState): ReceiverViewModel {
        val viewModel = mockk<ReceiverViewModel>(relaxed = true) {
            every { uiState } returns MutableStateFlow(state)
            every { isOffline } returns MutableStateFlow(false)
            every { pendingOfflineCount } returns MutableStateFlow(0)
        }
        compose.setContent { ReceiverHomeScreen(viewModel = viewModel, authViewModel = mockk(relaxed = true)) }
        return viewModel
    }

    private fun checkIn(type: CheckInResponseType) =
        CheckIn("c", "r", "f", "2026-03-16T09:00:00Z", source = CheckInSource.App, responseType = type)

    @Test
    fun `a sent request says so and offers no retry`() {
        show(ReceiverUiState(isLoading = false, urgent = UrgentState.Sent(UrgentKind.NeedHelp)))

        compose.onNodeWithText("Sent to your family").assertIsDisplayed()
        compose.onAllNodesWithText("Try again").assertCountEquals(0)
    }

    @Test
    fun `an unsent request says so, with a retry and a number to call`() {
        val failed = UrgentState.NotSent(UrgentKind.NeedHelp, UrgentFailure.NobodyReached)
        val viewModel = show(ReceiverUiState(isLoading = false, urgent = failed))

        compose.onNodeWithText("Not sent").assertIsDisplayed()
        compose.onNodeWithText("We couldn't reach anyone in your family. Please call someone now.").assertIsDisplayed()
        compose.onNodeWithText("Call 911").assertIsDisplayed()
        compose.onNodeWithText("Try again").performClick()
        verify { viewModel.retryUrgentRequest() }
    }

    @Test
    fun `a request still going out is not shown as sent`() {
        show(ReceiverUiState(isLoading = false, urgent = UrgentState.Sending(UrgentKind.CallMe)))

        compose.onNodeWithText("Telling your family...").assertIsDisplayed()
        compose.onAllNodesWithText("Sent to your family").assertCountEquals(0)
    }

    @Test
    fun `a day whose latest answer asked for help is not all set`() {
        show(ReceiverUiState(isLoading = false, hasCheckedInToday = true, lastCheckIn = checkIn(CheckInResponseType.NeedHelp)))

        compose.onNodeWithText("You asked for help").assertIsDisplayed()
        compose.onAllNodesWithText("You're all set!").assertCountEquals(0)
    }

    @Test
    fun `an ordinary check-in is still all set`() {
        show(ReceiverUiState(isLoading = false, hasCheckedInToday = true, lastCheckIn = checkIn(CheckInResponseType.Ok)))

        compose.onNodeWithText("You're all set!").assertIsDisplayed()
    }
}
