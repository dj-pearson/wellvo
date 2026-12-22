package net.dailyok.android.ui.screens.watchover

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.hilt.navigation.compose.hiltViewModel
import net.dailyok.android.data.models.WatchOver
import net.dailyok.android.ui.navigation.AuthState
import net.dailyok.android.ui.navigation.NotificationContext
import net.dailyok.android.ui.navigation.UserRole
import net.dailyok.android.viewmodels.AcceptInviteState
import net.dailyok.android.viewmodels.AcceptInviteViewModel
import net.dailyok.android.viewmodels.WatchOverViewModel

/**
 * What can come up over any home: an invite to a second family, and who this user
 * watches over. [role] is null until the user is known to have a home; the invite and
 * the tapped alert wait for it. With no family at all, the join screens take the invite.
 */
@Composable
fun WatchOverHost(
    authState: AuthState,
    role: UserRole?,
    hasNoFamily: Boolean,
    inviteToken: String?,
    onInviteHandled: () -> Unit,
    notification: NotificationContext?,
    onNotificationHandled: () -> Unit,
    onJoined: () -> Unit,
    acceptInvite: AcceptInviteViewModel = hiltViewModel(),
    watchOver: WatchOverViewModel = hiltViewModel(),
    content: @Composable () -> Unit
) {
    val invite by acceptInvite.state.collectAsState()
    val people by watchOver.state.collectAsState()
    val home = role.takeIf { authState is AuthState.Authenticated }

    LaunchedEffect(home != null, inviteToken) {
        if (home != null && inviteToken != null) {
            acceptInvite.openLink(inviteToken)
            onInviteHandled()
        }
    }

    LaunchedEffect(home, hasNoFamily, authState is AuthState.Unauthenticated, notification) {
        if (notification == null) return@LaunchedEffect
        if (home != null) {
            WatchOver.personToShow(notification.type, notification.receiverId)?.let {
                // The owner's dashboard is about their own family. Nobody else's shows
                // everyone they may be alerted about.
                watchOver.openAlert(it, openIfUnknown = notification.forViewer || home != UserRole.Owner)
            }
            onNotificationHandled()
        } else if (hasNoFamily || authState is AuthState.Unauthenticated) {
            onNotificationHandled()
        }
    }

    LaunchedEffect(authState is AuthState.Unauthenticated) {
        if (authState is AuthState.Unauthenticated) {
            acceptInvite.close()
            watchOver.close()
        }
    }

    // An invite to check in changes a viewer's home.
    LaunchedEffect(invite is AcceptInviteState.Joined) {
        if (invite is AcceptInviteState.Joined) onJoined()
    }

    val actions = remember(acceptInvite, watchOver) { WatchOverActions(watchOver::open, acceptInvite::enterCode) }
    CompositionLocalProvider(LocalWatchOverActions provides actions) { content() }

    WatchOverDialog(people, onRetry = watchOver::retry, onClose = watchOver::close)
    AcceptInviteDialog(
        state = invite,
        onCodeChange = acceptInvite::updateCode,
        onSubmitCode = acceptInvite::submitCode,
        onAccept = acceptInvite::accept,
        onRetry = acceptInvite::retry,
        onClose = acceptInvite::dismiss
    )
}
