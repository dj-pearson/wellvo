package net.dailyok.android.ui

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.Density
import net.dailyok.android.ui.screens.onboarding.GetStartedScreen
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The first screen for someone with no family, and the only way to its account deletion. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class, qualifiers = "w320dp-h480dp-mdpi")
class GetStartedScreenTest {

    @get:Rule(order = 0)
    val componentActivityRule = ComponentActivityRule()

    @get:Rule(order = 1)
    val compose = createComposeRule()

    @Test
    fun `every choice is reachable on a small phone at double text size`() {
        val chosen = mutableListOf<String>()
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, 2f)) {
                GetStartedScreen({ chosen += "invited" }, { chosen += "set up" }, { chosen += "sign out" })
            }
        }

        listOf("I was invited", "Set up check-ins for someone", "Sign out").forEach {
            compose.onNodeWithText(it).performScrollTo().performClick()
        }
        compose.onNodeWithText("Delete account").performScrollTo().assertIsDisplayed()
        assertEquals(listOf("invited", "set up", "sign out"), chosen)
    }
}
