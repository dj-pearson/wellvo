package net.dailyok.android.ui.screens.watchover

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import net.dailyok.android.R
import net.dailyok.android.data.models.InvitePreview
import net.dailyok.android.ui.components.GlassAlertDialog
import net.dailyok.android.viewmodels.AcceptInviteState

/** Asks someone who already uses the app whether to accept an invite. */
@Composable
fun AcceptInviteDialog(
    state: AcceptInviteState,
    onCodeChange: (String) -> Unit,
    onSubmitCode: () -> Unit,
    onAccept: () -> Unit,
    onRetry: () -> Unit,
    onClose: () -> Unit
) {
    when (state) {
        AcceptInviteState.Hidden -> Unit
        is AcceptInviteState.Checking -> if (!state.quietly) InviteDialog(
            title = stringResource(R.string.invite_checking),
            onClose = onClose,
            dismiss = stringResource(R.string.common_cancel)
        ) { CircularProgressIndicator(Modifier.size(32.dp)) }
        is AcceptInviteState.EnterCode -> InviteDialog(
            title = stringResource(R.string.invite_enter_code),
            onClose = onClose,
            dismiss = stringResource(R.string.common_cancel),
            confirm = stringResource(R.string.common_continue),
            confirmEnabled = state.code.length == 6 && !state.isLoading,
            onConfirm = onSubmitCode
        ) {
            Text(stringResource(R.string.invite_enter_code_body))
            OutlinedTextField(
                value = state.code,
                onValueChange = onCodeChange,
                label = { Text(stringResource(R.string.pairing_label)) },
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { onSubmitCode() }),
                singleLine = true,
                isError = state.error != null,
                enabled = !state.isLoading,
                modifier = Modifier.fillMaxWidth()
            )
            ErrorText(state.error)
        }
        is AcceptInviteState.Ask -> InviteDialog(
            title = askTitle(state.invite),
            onClose = onClose,
            dismiss = stringResource(R.string.invite_not_now),
            confirm = stringResource(R.string.invite_accept),
            confirmEnabled = !state.isLoading,
            onConfirm = onAccept
        ) {
            Text(askBody(state.invite))
            ErrorText(state.error)
        }
        is AcceptInviteState.Stopped -> InviteDialog(
            title = stringResource(R.string.invite_not_accepted),
            onClose = onClose,
            dismiss = stringResource(R.string.common_done),
            confirm = stringResource(R.string.watch_over_retry).takeIf { state.canRetry },
            onConfirm = onRetry
        ) { Text(state.message) }
        is AcceptInviteState.Joined -> JoinedDialog(state.invite, onClose)
    }
}

@Composable
private fun JoinedDialog(invite: InvitePreview, onClose: () -> Unit) {
    // Someone who only checked in through the app may never have been asked, and without
    // it no alert is shown.
    val askForNotifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { onClose() }
    val done = {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            askForNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            onClose()
        }
    }
    InviteDialog(
        title = stringResource(R.string.pairing_connected),
        onClose = done,
        confirm = stringResource(R.string.common_done),
        onConfirm = done
    ) {
        Text(stringResource(if (invite.isViewer) R.string.invite_joined_viewer else R.string.invite_joined_receiver))
    }
}

@Composable
private fun askTitle(invite: InvitePreview): String {
    val name = invite.ownerName?.takeIf(String::isNotBlank) ?: stringResource(R.string.invite_someone)
    return stringResource(if (invite.isViewer) R.string.invite_ask_viewer_title else R.string.invite_ask_receiver_title, name)
}

@Composable
private fun askBody(invite: InvitePreview): String {
    val time = invite.checkinTimeText()
    return when {
        invite.isViewer -> stringResource(R.string.invite_ask_viewer_body)
        time != null -> stringResource(R.string.invite_ask_receiver_body_at, time)
        else -> stringResource(R.string.invite_ask_receiver_body)
    }
}

@Composable
private fun InviteDialog(
    title: String,
    onClose: () -> Unit,
    dismiss: String? = null,
    confirm: String? = null,
    confirmEnabled: Boolean = true,
    onConfirm: () -> Unit = {},
    content: @Composable () -> Unit
) {
    GlassAlertDialog(
        onDismissRequest = onClose,
        title = { Text(title) },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()).padding(vertical = 4.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) { content() }
        },
        confirmButton = {
            if (confirm != null) TextButton(onClick = onConfirm, enabled = confirmEnabled) { Text(confirm) }
        },
        dismissButton = dismiss?.let { { TextButton(onClick = onClose) { Text(it) } } }
    )
}

@Composable
private fun ErrorText(message: String?) {
    if (message == null) return
    Text(
        text = message,
        color = MaterialTheme.colorScheme.error,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
    )
}
