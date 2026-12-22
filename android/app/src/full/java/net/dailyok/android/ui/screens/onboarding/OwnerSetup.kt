package net.dailyok.android.ui.screens.onboarding

import androidx.compose.runtime.Composable
import net.dailyok.android.viewmodels.FamilyViewModel

// What the full app does where src/receiver's OwnerSetup.kt shows a waitlist.

/** Whether this app can start a family and manage its plan. */
const val OWNER_SETUP_AVAILABLE = true

@Suppress("UNUSED_PARAMETER") // OnboardingScreen has its own way back.
@Composable
fun OwnerSetupScreen(onComplete: () -> Unit, onBack: () -> Unit) = OnboardingScreen(onComplete = onComplete)

@Composable
fun FirstReceiverWalkthrough(viewModel: FamilyViewModel, onDismiss: () -> Unit, onInviteSent: () -> Unit) =
    FirstReceiverWalkthroughSheet(viewModel = viewModel, onDismiss = onDismiss, onInviteSent = onInviteSent)
