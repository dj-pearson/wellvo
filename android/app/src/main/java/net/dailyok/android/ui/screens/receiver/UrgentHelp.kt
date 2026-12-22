package net.dailyok.android.ui.screens.receiver

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Phone
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import net.dailyok.android.R
import net.dailyok.android.data.models.UrgentContact
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentState

/**
 * "I need help": the same in standard and kid modes, before and after today's
 * check-in, and while the screen is loading or failed to. A red-outlined bar at the
 * bottom, unlike the green circle, and it only opens a choice.
 */
@Composable
fun NeedHelpBar(onOpen: () -> Unit, modifier: Modifier = Modifier) {
    val hint = stringResource(R.string.urgent_open_hint)
    Surface(modifier = modifier.fillMaxWidth(), color = MaterialTheme.colorScheme.surface) {
        OutlinedButton(
            onClick = onOpen,
            modifier = Modifier
                .padding(start = 20.dp, end = 20.dp, top = 16.dp, bottom = 12.dp)
                .fillMaxWidth()
                .heightIn(min = 56.dp)
                // A null action keeps the button's own and only names it for TalkBack.
                .semantics { onClick(label = hint, action = null) },
            shape = RoundedCornerShape(14.dp),
            border = BorderStroke(2.dp, MaterialTheme.colorScheme.error)
        ) {
            Icon(Icons.Default.Warning, contentDescription = null, tint = MaterialTheme.colorScheme.error)
            Spacer(Modifier.width(12.dp))
            Text(
                text = stringResource(R.string.urgent_i_need_help),
                style = MaterialTheme.typography.titleLarge,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurface,
                textAlign = TextAlign.Center
            )
        }
    }
}

/** Mirrors UrgentHelpView.swift. Closing it does not cancel a request being sent. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UrgentHelpSheet(
    state: UrgentState,
    contact: UrgentContact?,
    onSend: (UrgentKind) -> Unit,
    onRetry: () -> Unit,
    onReset: () -> Unit,
    onClose: () -> Unit
) {
    ModalBottomSheet(
        onDismissRequest = onClose,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ) {
        UrgentHelpContent(state, contact, onSend, onRetry, onReset, onClose)
    }
}

/**
 * Choose what to ask for, then see whether it reached anyone. Calling 911 stays on
 * screen throughout, and everything scrolls, so it holds up at the largest text size.
 */
@Composable
fun UrgentHelpContent(
    state: UrgentState,
    contact: UrgentContact?,
    onSend: (UrgentKind) -> Unit,
    onRetry: () -> Unit,
    onReset: () -> Unit,
    onClose: () -> Unit
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .verticalScroll(rememberScrollState())
            .padding(start = 20.dp, end = 20.dp, bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        when (state) {
            UrgentState.Idle -> {
                Text(
                    text = stringResource(R.string.urgent_what_do_you_need),
                    style = MaterialTheme.typography.headlineSmall,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.semantics { heading() }
                )
                Choice(
                    icon = Icons.Default.Phone,
                    title = stringResource(R.string.urgent_call_me),
                    detail = stringResource(R.string.urgent_call_me_detail),
                    onClick = { onSend(UrgentKind.CallMe) }
                )
                Choice(
                    icon = Icons.Default.Warning,
                    title = stringResource(R.string.urgent_i_need_help),
                    detail = stringResource(R.string.urgent_need_help_detail),
                    onClick = { onSend(UrgentKind.NeedHelp) }
                )
            }
            is UrgentState.Sending -> {
                UrgentOutcome(state)
                CallFamily(contact)
            }
            is UrgentState.Sent -> {
                UrgentOutcome(state)
                CallFamily(contact)
                Button(onClick = onClose, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                    Text(stringResource(R.string.urgent_done))
                }
            }
            is UrgentState.NotSent -> {
                UrgentOutcome(state)
                CallFamily(contact)
                Button(onClick = onRetry, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                    Text(stringResource(R.string.urgent_try_again))
                }
                TextButton(onClick = onReset, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                    Text(stringResource(R.string.urgent_something_else))
                }
            }
        }

        HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
        Text(stringResource(R.string.urgent_not_emergency_service), style = MaterialTheme.typography.bodyLarge)
        DialButton(stringResource(R.string.urgent_call_911), "911")
        if (state !is UrgentState.Sent) {
            TextButton(onClick = onClose, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                Text(stringResource(R.string.urgent_close))
            }
        }
    }
}

@Composable
private fun Choice(icon: ImageVector, title: String, detail: String, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(14.dp),
        color = MaterialTheme.colorScheme.surfaceVariant
    ) {
        Row(modifier = Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(
                icon,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.error,
                modifier = Modifier.size(28.dp)
            )
            Spacer(Modifier.width(16.dp))
            Column {
                Text(title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Text(detail, style = MaterialTheme.typography.bodyLarge)
            }
        }
    }
}
