package net.dailyok.android.ui.screens.owner

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import net.dailyok.android.R
import net.dailyok.android.data.models.UnreachedPrompt
import net.dailyok.android.ui.components.GlassAlertDialog
import net.dailyok.android.ui.screens.receiver.DialButton

/** "Check on them now" got to nobody: say so, and offer a call. */
@Composable
fun UnreachedPromptDialog(prompt: UnreachedPrompt, onDismiss: () -> Unit) {
    GlassAlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(prompt.title, prompt.name)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(stringResource(prompt.detail, prompt.name))
                val number = prompt.number
                if (number != null) {
                    DialButton(stringResource(R.string.urgent_call_person, prompt.name), number)
                } else {
                    Text(stringResource(R.string.prompt_no_number, prompt.name))
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.receiver_dismiss)) }
        }
    )
}
