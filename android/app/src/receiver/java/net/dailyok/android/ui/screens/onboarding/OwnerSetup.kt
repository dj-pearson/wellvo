package net.dailyok.android.ui.screens.onboarding

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import net.dailyok.android.R
import net.dailyok.android.viewmodels.FamilyViewModel
import net.dailyok.android.viewmodels.WaitlistState
import net.dailyok.android.viewmodels.WaitlistViewModel

// What the receiver-only app does where src/full's OwnerSetup.kt runs onboarding.

/** Whether this app can start a family and manage its plan. */
const val OWNER_SETUP_AVAILABLE = false

/** Starting a family is not possible in this app, so offer the waitlist. */
@Suppress("UNUSED_PARAMETER") // No family is ever created here.
@Composable
fun OwnerSetupScreen(
    onComplete: () -> Unit,
    onBack: () -> Unit,
    viewModel: WaitlistViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsState()
    val joined = state == WaitlistState.Joined

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(24.dp)
    ) {
        Spacer(Modifier.height(32.dp))
        Text(
            text = stringResource(if (joined) R.string.waitlist_joined_title else R.string.waitlist_title),
            style = MaterialTheme.typography.headlineMedium,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.semantics { heading(); liveRegion = LiveRegionMode.Polite }
        )
        Spacer(Modifier.height(16.dp))
        if (joined) {
            Text(stringResource(R.string.waitlist_joined_body), style = MaterialTheme.typography.bodyLarge)
        } else {
            Text(stringResource(R.string.waitlist_body), style = MaterialTheme.typography.bodyLarge)
            Spacer(Modifier.height(24.dp))
            Text(
                stringResource(R.string.waitlist_offer),
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = FontWeight.SemiBold
            )
            Spacer(Modifier.height(8.dp))
            Text(stringResource(R.string.waitlist_contact), style = MaterialTheme.typography.bodyMedium)
            if (state == WaitlistState.Failed) {
                Spacer(Modifier.height(16.dp))
                Text(
                    stringResource(R.string.waitlist_failed),
                    style = MaterialTheme.typography.bodyLarge,
                    color = MaterialTheme.colorScheme.error,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                )
            }
            Spacer(Modifier.height(24.dp))
            Button(
                onClick = viewModel::join,
                enabled = state != WaitlistState.Joining,
                modifier = Modifier.fillMaxWidth().heightIn(min = 56.dp)
            ) {
                Text(
                    stringResource(
                        if (state == WaitlistState.Joining) R.string.waitlist_joining else R.string.waitlist_join
                    )
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        TextButton(onClick = onBack, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            Text(stringResource(R.string.waitlist_back))
        }
    }
}

/** Never shown: the dashboard only offers it when [OWNER_SETUP_AVAILABLE]. */
@Suppress("UNUSED_PARAMETER")
@Composable
fun FirstReceiverWalkthrough(viewModel: FamilyViewModel, onDismiss: () -> Unit, onInviteSent: () -> Unit) = Unit
