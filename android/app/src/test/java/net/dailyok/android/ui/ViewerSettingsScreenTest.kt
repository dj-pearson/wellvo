package net.dailyok.android.ui

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.flow.MutableStateFlow
import net.dailyok.android.ui.screens.viewer.ViewerSettingsScreen
import net.dailyok.android.viewmodels.AlertEmailState
import net.dailyok.android.viewmodels.AlertEmailViewModel
import net.dailyok.android.viewmodels.AuthUiState
import net.dailyok.android.viewmodels.AuthViewModel
import net.dailyok.android.viewmodels.SettingsViewModel
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Someone who only gets alerts can delete their account too (TOP-026). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ViewerSettingsScreenTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    private val signedIn = MutableStateFlow(AuthUiState())
    private val auth = mockk<AuthViewModel>(relaxed = true) { every { uiState } returns signedIn }
    private val settings = mockk<SettingsViewModel>(relaxed = true) {
        every { user } returns MutableStateFlow(null)
        every { isLoading } returns MutableStateFlow(false)
        every { errorMessage } returns MutableStateFlow(null)
        every { successMessage } returns MutableStateFlow(null)
        every { showSignOutConfirmation } returns MutableStateFlow(false)
    }

    private val alertEmails = mockk<AlertEmailViewModel>(relaxed = true) {
        every { state } returns MutableStateFlow<AlertEmailState>(AlertEmailState.Unavailable)
    }

    @Test
    fun `a viewer can delete their account, after reading what it means`() {
        compose.setContent { ViewerSettingsScreen(settings, "viewer", authViewModel = auth, alertEmails = alertEmails) }

        compose.onNodeWithText("Delete account").performScrollTo().performClick()
        compose.onNodeWithText("tell the person who set up the family that you have left Daily OK", substring = true)
            .assertExists()
        verify(exactly = 0) { auth.deleteAccount() }

        compose.onNodeWithText("Delete my account").performClick()
        verify(exactly = 1) { auth.deleteAccount() }

        signedIn.value = AuthUiState(errorMessage = "Your account was not deleted.")
        compose.onNodeWithText("Your account was not deleted.").assertExists()
    }
}
