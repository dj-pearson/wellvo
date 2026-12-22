package net.dailyok.android

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.navigation.compose.rememberNavController
import androidx.lifecycle.lifecycleScope
import dagger.hilt.android.AndroidEntryPoint
import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.postgrest.postgrest
import javax.inject.Inject
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import net.dailyok.android.services.InstallInvite
import net.dailyok.android.ui.navigation.AuthState
import net.dailyok.android.ui.navigation.NotificationContext
import net.dailyok.android.ui.navigation.UserRole
import net.dailyok.android.ui.navigation.toModelRole
import net.dailyok.android.ui.navigation.toNavRole
import net.dailyok.android.ui.navigation.DailyOKNavHost
import net.dailyok.android.ui.theme.DailyOKTheme
import net.dailyok.android.util.InviteToken
import net.dailyok.android.viewmodels.AuthViewModel

@AndroidEntryPoint
class MainActivity : ComponentActivity() {

    companion object {
        /** "Call Now" on an urgent alert: the receiver to phone. */
        const val EXTRA_CALL_RECEIVER_ID = "call_receiver_id"
    }

    @Inject
    lateinit var supabase: SupabaseClient

    @Inject
    lateinit var installInvite: InstallInvite

    @Serializable
    private data class ReceiverPhone(val phone: String? = null)

    private var notificationContext by mutableStateOf<NotificationContext?>(null)
    private var pendingInviteToken by mutableStateOf<String?>(null)
    private var isAuthReady = false

    override fun onCreate(savedInstanceState: Bundle?) {
        val splashScreen = installSplashScreen()
        super.onCreate(savedInstanceState)

        // Hold splash screen until auth state resolves
        splashScreen.setKeepOnScreenCondition { !isAuthReady }

        enableEdgeToEdge()
        handleNotificationIntent(intent)
        handleDeepLinkIntent(intent)
        handleCallIntent(intent)
        lifecycleScope.launch {
            // The invite tapped before the app was installed. One tapped since wins.
            val token = installInvite.pendingToken()
            if (pendingInviteToken == null) pendingInviteToken = token
        }
        setContent {
            DailyOKTheme {
                DailyOKApp(
                    notificationContext = notificationContext,
                    onNotificationHandled = { notificationContext = null },
                    deepLinkInviteToken = pendingInviteToken,
                    onDeepLinkHandled = {
                        pendingInviteToken = null
                        installInvite.clear()
                    },
                    onAuthReady = { isAuthReady = true }
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleNotificationIntent(intent)
        handleDeepLinkIntent(intent)
        handleCallIntent(intent)
    }

    private fun handleCallIntent(intent: Intent?) {
        val receiverId = intent?.getStringExtra(EXTRA_CALL_RECEIVER_ID)
            ?.takeIf { uuidPattern.matches(it) } ?: return
        intent.removeExtra(EXTRA_CALL_RECEIVER_ID)
        val notificationId = intent.getIntExtra("extra_notification_id", -1)
        if (notificationId != -1) {
            androidx.core.app.NotificationManagerCompat.from(this).cancel(notificationId)
        }
        lifecycleScope.launch {
            val phone = try {
                supabase.postgrest.from("users")
                    .select { filter { eq("id", receiverId) } }
                    .decodeSingleOrNull<ReceiverPhone>()
                    ?.phone
            } catch (_: Exception) {
                null
            }
            if (!phone.isNullOrBlank()) {
                startActivity(Intent(Intent.ACTION_DIAL, Uri.parse("tel:$phone")))
            } else {
                android.widget.Toast.makeText(
                    this@MainActivity,
                    "Couldn't find their number. Call them from your contacts.",
                    android.widget.Toast.LENGTH_LONG
                ).show()
            }
        }
    }

    private val knownNotificationTypes = setOf(
        "CHECKIN_REQUEST", "URGENT_ALERT", "LOCATION_ALERT", "CHECKIN_REMINDER"
    )

    private val uuidPattern = Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

    private fun handleNotificationIntent(intent: Intent?) {
        val type = intent?.getStringExtra("notification_type") ?: return
        // Validate notification_type against known values
        if (type !in knownNotificationTypes) {
            intent.removeExtra("notification_type")
            return
        }
        // Validate request_id and receiver_id as UUID format
        val requestId = intent.getStringExtra("request_id")?.takeIf { uuidPattern.matches(it) }
        val receiverId = intent.getStringExtra("receiver_id")?.takeIf { uuidPattern.matches(it) }

        notificationContext = NotificationContext(
            type = type,
            requestId = requestId,
            receiverId = receiverId,
            forViewer = intent.getBooleanExtra("for_viewer", false)
        )
        intent.removeExtra("notification_type")
        intent.removeExtra("for_viewer")
        intent.removeExtra("request_id")
        intent.removeExtra("receiver_id")
    }

    private fun handleDeepLinkIntent(intent: Intent?) {
        val data = intent?.data ?: return

        // https://dailyok.net/invite/<token>?code=… (the invite text) and the
        // older https://dailyok.net/invite?token=… form. Only the query form
        // was read, so the links the server now sends were ignored.
        if ((data.host == "dailyok.net" || data.host == "www.dailyok.net") &&
            data.path?.startsWith("/invite") == true
        ) {
            val segments = data.pathSegments
            val token = if (segments.size == 2 && segments[0] == "invite") segments[1]
            else data.getQueryParameter("token")
            if (token != null && InviteToken.isValid(token)) {
                pendingInviteToken = token
                intent?.data = null
            }
        }

        // Handle dailyok://invite?token=<token>
        if (data.scheme == "dailyok" && data.host == "invite") {
            val token = data.getQueryParameter("token")
            if (token != null && InviteToken.isValid(token)) {
                pendingInviteToken = token
                intent?.data = null
            }
        }
    }
}

@Composable
fun DailyOKApp(
    modifier: Modifier = Modifier,
    notificationContext: NotificationContext? = null,
    onNotificationHandled: () -> Unit = {},
    deepLinkInviteToken: String? = null,
    onDeepLinkHandled: () -> Unit = {},
    onAuthReady: () -> Unit = {}
) {
    val navController = rememberNavController()
    val authViewModel: AuthViewModel = hiltViewModel()
    val authState by authViewModel.authState.collectAsState()
    val uiState by authViewModel.uiState.collectAsState()

    // Signal splash screen dismissal when auth state resolves
    androidx.compose.runtime.LaunchedEffect(authState) {
        if (authState !is AuthState.Loading) {
            onAuthReady()
        }
    }

    val pendingAutoJoin by authViewModel.pendingAutoJoin.collectAsState()
    val membership by authViewModel.membership.collectAsState()
    val setupChoice by authViewModel.setupChoice.collectAsState()

    // Route by actual family membership (AuthViewModel.resolveMembership), not
    // users.role, which is "owner" for every account until a join rewrites it.
    val userRole: UserRole? = (membership as? net.dailyok.android.viewmodels.Membership.Member)
        ?.role?.toNavRole()
    val membershipResolved = membership is net.dailyok.android.viewmodels.Membership.None
    val membershipFailed = membership is net.dailyok.android.viewmodels.Membership.Failed

    // Someone with a family is asked about the invite by WatchOverHost. Drop it on
    // sign-out, so it can't be redeemed later for whoever signs in next. (A cold
    // start from a link goes Loading -> Unauthenticated and keeps its token for the
    // sign-in that follows.)
    var wasAuthenticated by androidx.compose.runtime.remember { mutableStateOf(false) }
    androidx.compose.runtime.LaunchedEffect(authState) {
        if (authState is AuthState.Authenticated) wasAuthenticated = true
        if (authState is AuthState.Unauthenticated && wasAuthenticated) {
            wasAuthenticated = false
            onDeepLinkHandled()
        }
    }

    val hasAutoJoin = pendingAutoJoin != null
    // A link's token is redeemed by ReceiverOnboarding. After a phone-number
    // auto-join there is no token — the join already happened server-side.
    // (It used to pass the family id as the token, which then failed to redeem.)
    val showReceiverOnboarding = deepLinkInviteToken != null || hasAutoJoin

    if (uiState.showReauthPrompt) {
        AlertDialog(
            onDismissRequest = { authViewModel.dismissReauthPrompt() },
            title = { Text("Session Expired") },
            text = { Text("Your session has expired. Please sign in again.") },
            confirmButton = {
                TextButton(onClick = { authViewModel.dismissReauthPrompt() }) {
                    Text("OK")
                }
            }
        )
    }

    val appPrefs: net.dailyok.android.viewmodels.AppPreferencesViewModel = hiltViewModel()
    val hapticsEnabled by appPrefs.hapticsEnabled.collectAsState()

    androidx.compose.runtime.CompositionLocalProvider(
        net.dailyok.android.ui.theme.LocalDailyOKHapticsEnabled provides hapticsEnabled
    ) {
        net.dailyok.android.ui.screens.watchover.WatchOverHost(
            authState = authState,
            role = userRole,
            hasNoFamily = membershipResolved,
            inviteToken = deepLinkInviteToken,
            onInviteHandled = onDeepLinkHandled,
            notification = notificationContext,
            onNotificationHandled = onNotificationHandled,
            onJoined = authViewModel::retryMembership
        ) {
            Scaffold(modifier = modifier.fillMaxSize()) { innerPadding ->
                DailyOKNavHost(
                    navController = navController,
                    authState = authState,
                    userRole = userRole,
                    isOnboarding = setupChoice == net.dailyok.android.viewmodels.SetupChoice.OwnerSetup,
                    pendingInviteToken = deepLinkInviteToken,
                    showPairingCode = setupChoice == net.dailyok.android.viewmodels.SetupChoice.CodeEntry,
                    showReceiverOnboarding = showReceiverOnboarding,
                    membershipResolved = membershipResolved,
                    membershipFailed = membershipFailed,
                    onJoined = { role ->
                        authViewModel.onJoined(role.toModelRole())
                        onDeepLinkHandled()
                    },
                    onJoinCancelled = {
                        authViewModel.onJoinCancelled()
                        onDeepLinkHandled()
                    },
                    onChooseCodeEntry = authViewModel::chooseCodeEntry,
                    onChooseOwnerSetup = authViewModel::chooseOwnerSetup,
                    onBackToChoice = authViewModel::clearSetupChoice,
                    onJoinedResolveRole = {
                        authViewModel.onJoinedResolveRole()
                        onDeepLinkHandled()
                    },
                    onLeaveOwnerSetup = authViewModel::leaveOwnerSetup,
                    onRetryMembership = authViewModel::retryMembership,
                    onSignOut = authViewModel::signOut,
                    modifier = Modifier.padding(innerPadding)
                )
            }
        }
    }
}
