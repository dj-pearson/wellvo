package net.dailyok.android.ui

import android.app.Application
import android.content.Intent
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import net.dailyok.android.data.models.PromptDelivery
import net.dailyok.android.data.models.UnreachedPrompt
import net.dailyok.android.ui.screens.owner.UnreachedPromptDialog
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class UnreachedPromptDialogTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    @Test
    fun `it names what failed and offers a call`() {
        val prompt = mutableStateOf(UnreachedPrompt("Mom", "+1 (212) 555-0100", PromptDelivery.PhoneNotReached))
        var dismissed = false
        compose.setContent { UnreachedPromptDialog(prompt.value) { dismissed = true } }

        compose.onNodeWithText("Couldn't reach Mom's phone").assertIsDisplayed()
        compose.onNodeWithText("Call Mom").performClick()
        val call = shadowOf(ApplicationProvider.getApplicationContext<Application>()).nextStartedActivity
        assertEquals(Intent.ACTION_DIAL to "tel:%2B12125550100", call.action to call.dataString)

        // Someone who checks in by text: nothing about a phone that couldn't be reached.
        prompt.value = UnreachedPrompt("Mom", null, PromptDelivery.TextNotSent)
        compose.onNodeWithText("Couldn't text Mom").assertIsDisplayed()
        compose.onNodeWithText("Couldn't reach Mom's phone").assertDoesNotExist()
        compose.onNodeWithText("Call Mom").assertDoesNotExist()
        compose.onNodeWithText("no phone number saved for Mom", substring = true).assertIsDisplayed()

        compose.onNodeWithText("Dismiss").performClick()
        assertTrue(dismissed)
    }
}
