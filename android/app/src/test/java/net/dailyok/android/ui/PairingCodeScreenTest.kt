package net.dailyok.android.ui

import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.ActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContract
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.core.app.ActivityOptionsCompat
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.ui.screens.onboarding.PairingCodeScreen
import net.dailyok.android.viewmodels.PairingCodeViewModel
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class PairingCodeScreenTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    /** A code has no other step that asks, so a friend's phone would never show the alert. */
    @Test
    fun `joining by code asks to show notifications, and goes on when the answer is no`() {
        val asked = mutableListOf<Any?>()
        val registry = object : ActivityResultRegistry(), ActivityResultRegistryOwner {
            override val activityResultRegistry get() = this
            override fun <I, O> onLaunch(requestCode: Int, contract: ActivityResultContract<I, O>, input: I, options: ActivityOptionsCompat?) {
                asked += input
                dispatchResult(requestCode, false)
            }
        }
        val backend = FakeBackend { json("""{"success":true,"family_id":"f1","role":"viewer","checkin_time":null}""") }
        val viewModel = PairingCodeViewModel(ApiService(backend.client))
        var done = 0
        compose.setContent {
            CompositionLocalProvider(LocalActivityResultRegistryOwner provides registry) {
                PairingCodeScreen(onComplete = { done++ }, viewModel = viewModel)
            }
        }
        viewModel.updateCode("123456")
        viewModel.redeemPairingCode()
        compose.waitUntil(10_000) { compose.onAllNodesWithText("Continue").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("You don't need to check in yourself.", substring = true).assertIsDisplayed()

        compose.onNodeWithText("Continue").performClick()
        compose.waitForIdle()
        assertEquals(listOf<Any?>(android.Manifest.permission.POST_NOTIFICATIONS), asked)
        assertEquals(1, done)
    }
}
