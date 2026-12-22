package net.dailyok.android.ui

import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeLeft
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.flow.MutableStateFlow
import net.dailyok.android.services.SubscriptionService
import net.dailyok.android.services.SubscriptionTier
import net.dailyok.android.ui.screens.owner.SubscriptionScreen
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SubscriptionScreenTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val composeTestRule = createComposeRule()

    private fun assertAbsent(text: String) {
        composeTestRule.onAllNodesWithText(text, substring = true, ignoreCase = true)
            .assertCountEquals(0)
    }

    @Test
    fun `paywall carousel states the enforced limits and makes no false claims`() {
        val service = mockk<SubscriptionService>(relaxed = true) {
            every { currentTier } returns MutableStateFlow(SubscriptionTier.Free)
            every { products } returns MutableStateFlow(emptyList())
        }
        composeTestRule.setContent { SubscriptionScreen(subscriptionService = service) }

        val pages = listOf(
            "Room for your circle" to
                "Caregiver: 1 Receiver + 3 Viewers. Family: 3 Receivers + 5 Viewers. Family+: 6 Receivers + 10 Viewers.",
            "Smart escalation alerts" to null,
            "Pattern insights" to null,
            "Check-in history" to null,
            "Privacy-first by design" to
                "Encrypted in transit (TLS 1.2+) and at rest, row-level access controls, and only the data we need."
        )
        pages.forEachIndexed { i, (title, body) ->
            composeTestRule.onNodeWithText(title).assertIsDisplayed()
            body?.let { composeTestRule.onNodeWithText(it).assertIsDisplayed() }
            assertAbsent("unlimited family")
            assertAbsent("end-to-end")
            assertAbsent("parent of two")
            if (i < pages.lastIndex) {
                composeTestRule.onNodeWithText(title).performTouchInput {
                    swipeLeft(startX = right, endX = right - 900f, durationMillis = 200)
                }
                composeTestRule.waitForIdle()
            }
        }
        composeTestRule.onNodeWithText("Monthly").assertIsDisplayed()
    }
}
