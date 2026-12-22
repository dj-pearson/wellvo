package net.dailyok.android.ui.components

import androidx.activity.ComponentActivity
import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import net.dailyok.android.R
import net.dailyok.android.viewmodels.AuthViewModel

/**
 * Account deletion for people without the owner's Settings screen. Google Play
 * requires a way to delete an account inside any app that can create one.
 *
 * Uses the activity's AuthViewModel. A new one would look up the membership and try
 * auto-join again, joining someone to a family behind the screen they are on.
 */
@Composable
fun DeleteAccountDialog(
    onDismiss: () -> Unit,
    viewModel: AuthViewModel = hiltViewModel(LocalContext.current as ComponentActivity),
    /** What it means for this person and their family. */
    @StringRes body: Int = R.string.delete_account_body
) {
    val state by viewModel.uiState.collectAsState()
    GlassAlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.delete_account_title)) },
        text = {
            Column {
                Text(stringResource(body))
                state.errorMessage?.let {
                    Spacer(Modifier.height(12.dp))
                    Text(it, color = MaterialTheme.colorScheme.error)
                }
            }
        },
        confirmButton = {
            TextButton(onClick = viewModel::deleteAccount, enabled = !state.isLoading) {
                Text(stringResource(R.string.delete_account_confirm), color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.delete_account_keep)) }
        }
    )
}
