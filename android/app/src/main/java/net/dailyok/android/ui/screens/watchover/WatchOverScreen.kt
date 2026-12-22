package net.dailyok.android.ui.screens.watchover

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Link
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import net.dailyok.android.R
import net.dailyok.android.data.models.WatchOver
import net.dailyok.android.data.models.WatchedPerson
import net.dailyok.android.ui.screens.receiver.DialButton
import net.dailyok.android.viewmodels.LastCheckIn
import net.dailyok.android.viewmodels.WatchOverState
import java.time.Instant
import java.time.ZoneId

/** Opens the list and the code entry, which the activity hosts, from any home. */
class WatchOverActions(val showPeople: () -> Unit = {}, val enterCode: () -> Unit = {})

val LocalWatchOverActions = staticCompositionLocalOf { WatchOverActions() }

/** The two ways in, for a settings screen. */
@Composable
fun WatchOverSettings() {
    val actions = LocalWatchOverActions.current
    Column(Modifier.fillMaxWidth()) {
        TextButton(onClick = actions.showPeople, modifier = Modifier.fillMaxWidth()) {
            Text(stringResource(R.string.watch_over_title), Modifier.fillMaxWidth(), textAlign = TextAlign.Start)
        }
        TextButton(onClick = actions.enterCode, modifier = Modifier.fillMaxWidth()) {
            Text(stringResource(R.string.invite_enter_code), Modifier.fillMaxWidth(), textAlign = TextAlign.Start)
        }
    }
}

/** The same two, for the check-in screen's menu. */
@Composable
fun WatchOverMenuItems(onChosen: () -> Unit) {
    val actions = LocalWatchOverActions.current
    DropdownMenuItem(
        text = { Text(stringResource(R.string.watch_over_title)) },
        leadingIcon = { Icon(Icons.Default.Visibility, contentDescription = null) },
        onClick = { onChosen(); actions.showPeople() }
    )
    DropdownMenuItem(
        text = { Text(stringResource(R.string.invite_enter_code)) },
        leadingIcon = { Icon(Icons.Default.Link, contentDescription = null) },
        onClick = { onChosen(); actions.enterCode() }
    )
}

@Composable
fun WatchOverDialog(state: WatchOverState, onRetry: () -> Unit, onClose: () -> Unit) {
    if (!state.isOpen) return
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        WatchOverScreen(state, onRetry, onClose)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WatchOverScreen(state: WatchOverState, onRetry: () -> Unit, onClose: () -> Unit) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.watch_over_title)) },
                navigationIcon = {
                    IconButton(onClick = onClose) {
                        Icon(Icons.Default.Close, contentDescription = stringResource(R.string.watch_over_close))
                    }
                }
            )
        }
    ) { padding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(padding),
            contentPadding = PaddingValues(horizontal = 24.dp, vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            when {
                state.failed -> item {
                    Text(stringResource(R.string.watch_over_failed), style = MaterialTheme.typography.bodyLarge)
                    Button(onClick = onRetry, modifier = Modifier.padding(top = 16.dp)) {
                        Text(stringResource(R.string.watch_over_retry))
                    }
                }
                state.people == null -> item { CircularProgressIndicator() }
                state.people.isEmpty() -> item {
                    Text(stringResource(R.string.watch_over_empty), style = MaterialTheme.typography.bodyLarge)
                }
                else -> items(state.ordered, key = { it.userId + it.familyId }) { person ->
                    PersonRow(
                        person = person,
                        lastCheckIn = state.lastCheckIns[person.userId to person.familyId],
                        isAlert = person.userId == state.alertAbout
                    )
                }
            }
        }
    }
}

@Composable
private fun PersonRow(person: WatchedPerson, lastCheckIn: LastCheckIn?, isAlert: Boolean) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (isAlert) {
            Text(
                stringResource(R.string.watch_over_alert),
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.error
            )
        }
        Text(
            person.name,
            style = MaterialTheme.typography.titleLarge,
            modifier = Modifier.semantics { heading() }
        )
        if (person.familyName != person.name) {
            Text(person.familyName, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        lastCheckInText(lastCheckIn)?.let { Text(it, style = MaterialTheme.typography.bodyLarge) }
        if (person.phone != null) {
            DialButton(stringResource(R.string.watch_over_call, person.name), person.phone)
        } else {
            Text(stringResource(R.string.watch_over_no_phone, person.name), style = MaterialTheme.typography.bodyLarge)
        }
        HorizontalDivider(Modifier.padding(top = 8.dp))
    }
}

@Composable
private fun lastCheckInText(last: LastCheckIn?): String? = when (last) {
    null -> null
    LastCheckIn.Never -> stringResource(R.string.watch_over_never)
    is LastCheckIn.At -> WatchOver.describe(last.time, Instant.now(), ZoneId.systemDefault())
        ?.let { stringResource(R.string.watch_over_last, it) }
}
