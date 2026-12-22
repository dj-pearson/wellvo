package net.dailyok.android.ui

import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.flow.MutableStateFlow
import net.dailyok.android.data.models.Mood
import net.dailyok.android.data.models.DailyOKAlert
import net.dailyok.android.ui.screens.owner.DashboardScreen
import net.dailyok.android.viewmodels.DashboardViewModel
import net.dailyok.android.viewmodels.FamilyViewModel
import net.dailyok.android.viewmodels.ReceiverCheckInStatus
import net.dailyok.android.viewmodels.ReceiverStatusCard
import net.dailyok.android.viewmodels.WeeklySummary
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class DashboardScreenTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val composeTestRule = createComposeRule()

    private fun createViewModel(
        cards: List<ReceiverStatusCard> = emptyList(),
        summary: WeeklySummary? = null,
        isLoading: Boolean = false,
        errorMessage: String? = null,
        alerts: List<DailyOKAlert> = emptyList()
    ): DashboardViewModel {
        return mockk(relaxed = true) {
            every { receiverCards } returns MutableStateFlow(cards)
            every { weeklySummary } returns MutableStateFlow(summary)
            every { this@mockk.isLoading } returns MutableStateFlow(isLoading)
            every { this@mockk.errorMessage } returns MutableStateFlow(errorMessage)
            every { successMessage } returns MutableStateFlow(null)
            every { sendingCheckInFor } returns MutableStateFlow(emptySet())
            every { unreachedPrompt } returns MutableStateFlow(null)
            every { cooldownUntil } returns MutableStateFlow(emptyMap())
            every { this@mockk.alerts } returns MutableStateFlow(alerts)
        }
    }

    // The empty state auto-opens the add-a-receiver walkthrough, which reads these.
    private fun createFamilyViewModel(): FamilyViewModel {
        return mockk(relaxed = true) {
            every { isInviting } returns MutableStateFlow(false)
            every { inviteSuccess } returns MutableStateFlow(false)
            every { inviteError } returns MutableStateFlow(null)
            every { inviteToSend } returns MutableStateFlow(null)
        }
    }

    @Test
    fun `empty state shows no receivers message`() {
        val viewModel = createViewModel()

        composeTestRule.setContent {
            DashboardScreen(
                viewModel = viewModel,
                userId = "test-user",
                familyViewModel = createFamilyViewModel()
            )
        }

        composeTestRule.onNodeWithText("Add Your First Family Member").assertIsDisplayed()
    }

    @Test
    fun `receiver cards render with correct status`() {
        val cards = listOf(
            ReceiverStatusCard(
                id = "1",
                memberId = "m1",
                name = "Mom",
                avatarUrl = null,
                status = ReceiverCheckInStatus.CheckedIn,
                lastCheckIn = "2026-03-27T09:00:00Z",
                streak = 5,
                mood = Mood.Happy,
                hasNotificationsEnabled = true,
                checkedInTime = "9:00 AM",
                locationLabel = null,
                kidResponseType = null
            )
        )
        val viewModel = createViewModel(cards = cards)

        composeTestRule.setContent {
            DashboardScreen(
                viewModel = viewModel,
                userId = "test-user",
                familyViewModel = createFamilyViewModel()
            )
        }

        // Once in today's timeline, once on the status card.
        val names = composeTestRule.onAllNodesWithText("Mom")
        names.assertCountEquals(2)
        names[0].assertIsDisplayed()
        names[1].assertIsDisplayed()
        composeTestRule.onNodeWithContentDescription("Mom, Checked In, 5 day streak").assertIsDisplayed()
        composeTestRule.onNodeWithText("Checked In").assertIsDisplayed()
    }

    @Test
    fun `weekly summary displays when available`() {
        val cards = listOf(
            ReceiverStatusCard(
                id = "1",
                memberId = "m1",
                name = "Dad",
                avatarUrl = null,
                status = ReceiverCheckInStatus.Pending,
                lastCheckIn = null,
                streak = 0,
                mood = null,
                hasNotificationsEnabled = true,
                checkedInTime = null,
                locationLabel = null,
                kidResponseType = null
            )
        )
        val summary = WeeklySummary(
            consistencyPercentage = 85.0,
            averageCheckInTime = "9:15 AM",
            totalCheckIns = 6,
            totalExpected = 7,
            moodBreakdown = mapOf(Mood.Happy to 4, Mood.Neutral to 2)
        )
        val viewModel = createViewModel(cards = cards, summary = summary)

        composeTestRule.setContent {
            DashboardScreen(
                viewModel = viewModel,
                userId = "test-user",
                familyViewModel = createFamilyViewModel()
            )
        }

        composeTestRule.onNodeWithText("85%").assertIsDisplayed()
        composeTestRule.onNodeWithText("9:15 AM").assertIsDisplayed()
    }

    @Test
    fun `loading state shows skeleton`() {
        val viewModel = createViewModel(isLoading = true)

        composeTestRule.setContent {
            DashboardScreen(
                viewModel = viewModel,
                userId = "test-user",
                familyViewModel = createFamilyViewModel()
            )
        }

        composeTestRule.onNodeWithContentDescription("Loading dashboard").assertIsDisplayed()
    }
}
