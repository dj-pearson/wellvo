package net.dailyok.android.ui.screens.receiver

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import net.dailyok.android.R
import net.dailyok.android.data.models.UrgentContact
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.ui.components.GlassCard
import net.dailyok.android.ui.theme.DailyOKGlass

/** Says whether a request for help was sent, and what to do when it wasn't. */
@Composable
fun UrgentStatusCard(
    state: UrgentState,
    onRetry: () -> Unit,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    contact: UrgentContact? = null
) {
    if (state is UrgentState.Idle) return
    GlassCard(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(DailyOKGlass.RadiusMedium)
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            UrgentOutcome(state)
            if (state is UrgentState.NotSent) {
                Text(
                    text = stringResource(R.string.urgent_not_emergency_service),
                    style = MaterialTheme.typography.bodyMedium
                )
                CallFamily(contact)
                Button(onClick = onRetry, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.urgent_try_again))
                }
                DialButton(stringResource(R.string.urgent_call_911), "911")
            }
            if (state !is UrgentState.Sending) {
                TextButton(onClick = onDismiss, modifier = Modifier.align(Alignment.End)) {
                    Text(stringResource(R.string.receiver_dismiss))
                }
            }
        }
    }
}

/** The headline and explanation, read out as soon as the result is known. */
@Composable
fun UrgentOutcome(state: UrgentState) {
    val title = state.title ?: return
    Column(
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
                color = if (state is UrgentState.NotSent) MaterialTheme.colorScheme.error
                    else MaterialTheme.colorScheme.onSurface
            )
        }
        state.detail?.let {
            Text(text = stringResource(it), style = MaterialTheme.typography.bodyLarge)
        }
    }
}

/** Phone the family contact, or say that no number is known. */
@Composable
fun CallFamily(contact: UrgentContact?) {
    val number = contact?.let { UrgentContact.dialable(it.phone) }
    if (contact != null && number != null) {
        DialButton(stringResource(R.string.urgent_call_person, contact.name), number)
    } else {
        Text(stringResource(R.string.urgent_no_family_number), style = MaterialTheme.typography.bodyLarge)
    }
}

/** Opens the phone app with [number] filled in, and says so when there is none. */
@Composable
fun DialButton(label: String, number: String) {
    val context = LocalContext.current
    var cannotCall by remember { mutableStateOf(false) }
    OutlinedButton(
        onClick = { cannotCall = !dial(context, number) },
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
    ) {
        Text(label, textAlign = TextAlign.Center)
    }
    if (cannotCall) {
        Text(
            text = stringResource(R.string.urgent_cannot_call),
            style = MaterialTheme.typography.bodyLarge,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Assertive }
        )
    }
}

private fun dial(context: Context, number: String): Boolean = try {
    context.startActivity(Intent(Intent.ACTION_DIAL, Uri.fromParts("tel", number, null)))
    true
} catch (_: ActivityNotFoundException) {
    false
}
