package net.dailyok.android.ui.screens.receiver

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import net.dailyok.android.R
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.ui.components.GlassCard
import net.dailyok.android.ui.theme.DailyOKGlass

/** Says whether a request for help was sent, and what to do when it wasn't. */
@Composable
fun UrgentStatusCard(
    state: UrgentState,
    onRetry: () -> Unit,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier
) {
    val title = state.title ?: return
    val context = LocalContext.current
    val notSent = state is UrgentState.NotSent

    GlassCard(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(DailyOKGlass.RadiusMedium)
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Column(
                // Read out as soon as the result is known.
                modifier = Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Assertive },
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    if (state is UrgentState.Sending) {
                        CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                    }
                    Text(
                        text = stringResource(title),
                        style = MaterialTheme.typography.titleLarge,
                        color = if (notSent) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface
                    )
                }
                state.detail?.let {
                    Text(text = stringResource(it), style = MaterialTheme.typography.bodyLarge)
                }
            }

            if (notSent) {
                Text(
                    text = stringResource(R.string.urgent_not_emergency_service),
                    style = MaterialTheme.typography.bodyMedium
                )
                Button(onClick = onRetry, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.urgent_try_again))
                }
                OutlinedButton(
                    onClick = { context.startActivity(Intent(Intent.ACTION_DIAL, Uri.parse("tel:911"))) },
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Text(stringResource(R.string.urgent_call_911))
                }
            }
            if (state !is UrgentState.Sending) {
                TextButton(onClick = onDismiss, modifier = Modifier.align(Alignment.End)) {
                    Text(stringResource(R.string.receiver_dismiss))
                }
            }
        }
    }
}
