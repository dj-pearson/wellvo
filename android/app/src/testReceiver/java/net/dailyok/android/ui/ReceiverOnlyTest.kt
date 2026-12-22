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
import net.dailyok.android.BuildConfig
import net.dailyok.android.ui.screens.onboarding.OWNER_SETUP_AVAILABLE
import net.dailyok.android.ui.screens.onboarding.OwnerSetupScreen
import net.dailyok.android.viewmodels.WaitlistState
import net.dailyok.android.viewmodels.WaitlistViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What the receiver flavour leaves out, and what it shows instead of starting a family. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReceiverOnlyTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    private val state = MutableStateFlow(WaitlistState.NotJoined)
    private val viewModel = mockk<WaitlistViewModel>(relaxed = true) { every { this@mockk.state } returns this@ReceiverOnlyTest.state }

    @Test
    fun `billing, the paywall and owner onboarding are not in this app`() {
        listOf(
            "com.android.billingclient.api.BillingClient",
            "net.dailyok.android.services.SubscriptionService",
            "net.dailyok.android.ui.screens.owner.SubscriptionScreenKt",
            "net.dailyok.android.ui.components.PaywallFeatureCarouselKt",
            "net.dailyok.android.ui.screens.onboarding.OnboardingScreenKt",
            "net.dailyok.android.ui.screens.onboarding.FirstReceiverWalkthroughSheetKt",
            "net.dailyok.android.viewmodels.OnboardingViewModel"
        ).forEach { assertThrows(it, ClassNotFoundException::class.java) { Class.forName(it) } }
        assertFalse(OWNER_SETUP_AVAILABLE)
        // The same check finds a class that is there.
        Class.forName("net.dailyok.android.services.FamilyService")
        // One Play listing with the full app: see app/build.gradle.kts.
        assertEquals("net.dailyok.android", BuildConfig.APPLICATION_ID)
    }

    @Test
    fun `starting a family offers the waitlist`() {
        var back = 0
        compose.setContent { OwnerSetupScreen(onComplete = { error("no family here") }, onBack = { back++ }, viewModel = viewModel) }

        compose.onNodeWithText("You can't start a family on Android yet").assertIsDisplayed()
        compose.onNodeWithText("Join the waitlist").performClick()
        verify(exactly = 1) { viewModel.join() }

        state.value = WaitlistState.Failed
        compose.onNodeWithText("You're not on the waitlist yet. Check your connection and try again.").assertIsDisplayed()

        state.value = WaitlistState.Joined
        compose.onNodeWithText("You're on the waitlist").assertIsDisplayed()
        compose.onAllNodesWithText("Join the waitlist").assertCountEquals(0)
        compose.onNodeWithText("Back").performClick()
        assertTrue(back == 1)
    }
}
