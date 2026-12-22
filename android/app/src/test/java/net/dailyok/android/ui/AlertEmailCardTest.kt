package net.dailyok.android.ui

import android.app.Application
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.isToggleable
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import net.dailyok.android.ui.components.AlertEmailCard
import net.dailyok.android.viewmodels.AlertEmailState
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class AlertEmailCardTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    @Test
    fun `it names the address, says what is wrong, and hides without the setting`() {
        val state = mutableStateOf<AlertEmailState>(AlertEmailState.Ready(isOn = false, address = "ann@example.com"))
        val changes = mutableListOf<Boolean>()
        var retries = 0
        compose.setContent { AlertEmailCard(state.value, onChange = { changes += it }, onRetry = { retries++ }) }

        compose.onNodeWithText("ann@example.com", substring = true).assertIsDisplayed()
        compose.onNode(isToggleable()).assertIsOff().performClick()
        assertEquals(listOf(true), changes)

        state.value = AlertEmailState.Ready(isOn = false, address = "ann@example.com", saveFailed = true)
        compose.onNodeWithText("still off", substring = true).assertIsDisplayed()

        state.value = AlertEmailState.Ready(isOn = false, address = null)
        compose.onNodeWithText("no confirmed email address", substring = true).assertIsDisplayed()
        compose.onNode(isToggleable()).assertIsNotEnabled()

        state.value = AlertEmailState.Failed
        compose.onNode(isToggleable()).assertDoesNotExist()
        compose.onNodeWithText("Try again").performClick()
        assertEquals(1, retries)

        state.value = AlertEmailState.Unavailable
        compose.onNodeWithText("Email").assertDoesNotExist()
    }
}
