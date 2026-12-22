package net.dailyok.android.ui.components

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import net.dailyok.android.R
import net.dailyok.android.viewmodels.AlertEmailState
import net.dailyok.android.viewmodels.AlertEmailViewModel

/** The alert email switch, for an owner's or a viewer's settings. */
@Composable
fun AlertEmailCard(viewModel: AlertEmailViewModel = hiltViewModel()) {
    val state by viewModel.state.collectAsState()
    val lifecycleOwner = LocalLifecycleOwner.current

    // Now, and when the app comes back: they may have used the link in an email to stop them.
    DisposableEffect(lifecycleOwner, viewModel) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) viewModel.load()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    AlertEmailCard(state = state, onChange = viewModel::setOn, onRetry = viewModel::load)
}

@Composable
fun AlertEmailCard(state: AlertEmailState, onChange: (Boolean) -> Unit, onRetry: () -> Unit) {
    if (state is AlertEmailState.Checking || state is AlertEmailState.Unavailable) return
    Card(
        modifier = Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow)
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Text(
                text = stringResource(R.string.alert_email_section),
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.primary
            )
            if (state is AlertEmailState.Ready) {
                AlertEmailSwitch(state, onChange)
            } else {
                Text(
                    text = stringResource(R.string.alert_email_load_failed),
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.padding(top = 12.dp)
                )
                TextButton(onClick = onRetry) { Text(stringResource(R.string.alert_email_try_again)) }
            }
        }
    }
}

@Composable
private fun AlertEmailSwitch(state: AlertEmailState.Ready, onChange: (Boolean) -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .toggleable(
                value = state.isOn,
                enabled = state.canChange,
                role = Role.Switch,
                onValueChange = onChange
            ),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(
            text = stringResource(R.string.alert_email_switch),
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.Medium,
            modifier = Modifier.weight(1f)
        )
        Spacer(modifier = Modifier.width(12.dp))
        Switch(checked = state.isOn, onCheckedChange = null, enabled = state.canChange)
    }
    if (state.saveFailed) {
        Text(
            text = stringResource(
                if (state.isOn) R.string.alert_email_still_on else R.string.alert_email_still_off
            ),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.error,
            modifier = Modifier
                .padding(bottom = 8.dp)
                .semantics { liveRegion = LiveRegionMode.Polite }
        )
    }
    Text(
        text = state.address?.let { stringResource(R.string.alert_email_explanation, it) }
            ?: stringResource(R.string.alert_email_no_address),
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant
    )
}
