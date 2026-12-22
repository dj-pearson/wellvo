package net.dailyok.android.services

import net.dailyok.android.R
import net.dailyok.android.data.models.UrgentFailure
import net.dailyok.android.data.models.UrgentKind
import net.dailyok.android.data.models.UrgentState
import net.dailyok.android.DailyOKApplication
import androidx.core.app.NotificationCompat
import android.app.PendingIntent
import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.Uri
import net.dailyok.android.util.DebugLog as Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import dagger.hilt.android.AndroidEntryPoint
import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import javax.inject.Inject

@AndroidEntryPoint
class CheckInNotificationReceiver : BroadcastReceiver() {

    @Inject
    lateinit var checkInService: CheckInService

    @Inject
    lateinit var supabase: SupabaseClient

    private val receiverScope = CoroutineScope(Dispatchers.IO + SupervisorJob())

    companion object {
        private const val TAG = "CheckInReceiver"
        private const val URGENT_BUDGET_MS = 45_000L
    }

    override fun onReceive(context: Context, intent: Intent) {
        val notificationId = intent.getIntExtra(DailyOKFirebaseMessagingService.EXTRA_NOTIFICATION_ID, -1)

        // Dismiss the notification
        if (notificationId != -1) {
            NotificationManagerCompat.from(context).cancel(notificationId)
        }

        when (intent.action) {
            DailyOKFirebaseMessagingService.ACTION_CHECKIN_OK,
            DailyOKFirebaseMessagingService.ACTION_CHECKIN_NEED_HELP,
            DailyOKFirebaseMessagingService.ACTION_CHECKIN_CALL_ME -> {
                handleCheckInAction(context, intent)
            }
            DailyOKFirebaseMessagingService.ACTION_CALL_NOW -> {
                handleCallNow(context, intent)
            }
            else -> Log.w(TAG, "Unknown action: ${intent.action}")
        }
    }

    private fun handleCheckInAction(context: Context, intent: Intent) {
        val pendingResult = goAsync()
        receiverScope.launch {
            try {
                respond(context, intent)
            } finally {
                pendingResult.finish()
            }
        }
    }

    /** Send the answer behind a notification button. */
    internal suspend fun respond(context: Context, intent: Intent) {
        val requestId = intent.getStringExtra(DailyOKFirebaseMessagingService.EXTRA_REQUEST_ID)
        if (requestId == null) {
            Log.e(TAG, "No request ID in check-in action")
            return
        }

        // The tap came from a notification whatever the button; WHICH button
        // is the response type. It used to go in `source` ("need_help") with
        // no response_type, so the server recorded every button as "ok".
        val source = "notification"
        val urgent = when (intent.action) {
            DailyOKFirebaseMessagingService.ACTION_CHECKIN_NEED_HELP -> UrgentKind.NeedHelp
            DailyOKFirebaseMessagingService.ACTION_CHECKIN_CALL_ME -> UrgentKind.CallMe
            else -> null
        }
        val responseType = urgent?.responseType ?: "ok"

        if (net.dailyok.android.BuildConfig.DEBUG) {
            Log.d(TAG, "Processing check-in response: type=$responseType")
        }

        val batteryLevel = CheckInService.getBatteryLevel(context)
        val location = getLastKnownLocation(context)
        val slotKey = intent.getStringExtra(DailyOKFirebaseMessagingService.EXTRA_SLOT_KEY)

        if (urgent != null) {
            showUrgentResult(context, sendUrgent(urgent, requestId, slotKey, batteryLevel, location))
            return
        }

        try {
            checkInService.respondToCheckIn(
                requestId = requestId,
                source = source,
                responseType = responseType,
                latitude = location?.first,
                longitude = location?.second,
                locationAccuracy = location?.third,
                batteryLevel = batteryLevel,
                slotKey = slotKey
            )
            Log.d(TAG, "Check-in response sent successfully")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to send check-in response", e)
            // The prompt was already dismissed. Say it didn't send, or the
            // receiver believes their family was told.
            showResult(
                context,
                title = "Your check-in didn't send",
                text = "Open Daily OK and tap I'm OK to try again."
            )
        }
    }

    private suspend fun sendUrgent(
        kind: UrgentKind,
        requestId: String,
        slotKey: String?,
        batteryLevel: Double?,
        location: Triple<Double, Double, Double>?
    ): UrgentState = try {
        // Android stops a broadcast after about a minute. Finish first, so the
        // receiver always hears how it ended.
        withTimeoutOrNull(URGENT_BUDGET_MS) {
            val result = checkInService.sendUrgentResponse(
                kind = kind,
                requestId = requestId,
                source = "notification",
                latitude = location?.first,
                longitude = location?.second,
                locationAccuracy = location?.third,
                batteryLevel = batteryLevel,
                slotKey = slotKey
            )
            UrgentState.from(kind, result.alerted)
        } ?: UrgentState.NotSent(kind, UrgentFailure.Unconfirmed)
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.e(TAG, "Failed to send urgent response", e)
        UrgentState.NotSent(kind, UrgentFailure.from(e, wasOnline = true))
    }

    /** The prompt is gone, so say whether anyone was told. */
    private fun showUrgentResult(context: Context, state: UrgentState) {
        showResult(
            context,
            title = context.getString(state.title ?: return),
            text = context.getString(state.detail ?: return)
        )
    }

    private fun showResult(context: Context, title: String, text: String) {
        val openApp = PendingIntent.getActivity(
            context, 0,
            Intent(context, net.dailyok.android.MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(context, DailyOKApplication.CHANNEL_CHECKIN_REQUESTS)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(openApp)
            .build()
        try {
            NotificationManagerCompat.from(context).notify("checkin_send_failed".hashCode(), notification)
        } catch (e: SecurityException) {
            Log.e(TAG, "Notification permission not granted", e)
        }
    }

    private fun handleCallNow(context: Context, intent: Intent) {
        val receiverId = intent.getStringExtra(DailyOKFirebaseMessagingService.EXTRA_RECEIVER_ID)
        if (receiverId == null) {
            Log.e(TAG, "No receiver ID for Call Now action")
            return
        }

        val pendingResult = goAsync()
        receiverScope.launch {
            try {
                val user = supabase.postgrest.from("users")
                    .select {
                        filter { eq("id", receiverId) }
                    }
                    .decodeSingleOrNull<UserPhone>()

                val phone = user?.phone
                if (phone != null) {
                    val callIntent = Intent(Intent.ACTION_DIAL, Uri.parse("tel:$phone")).apply {
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK
                    }
                    context.startActivity(callIntent)
                    Log.d(TAG, "Opened dialer for receiver")
                } else {
                    Log.w(TAG, "No phone number found for receiver")
                }
            } catch (e: Exception) {
                Log.e(TAG, "Failed to look up receiver phone", e)
            } finally {
                pendingResult.finish()
            }
        }
    }

    @Suppress("MissingPermission")
    private fun getLastKnownLocation(context: Context): Triple<Double, Double, Double>? {
        val hasPermission = ContextCompat.checkSelfPermission(
            context, Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED || ContextCompat.checkSelfPermission(
            context, Manifest.permission.ACCESS_COARSE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        if (!hasPermission) return null

        val locationManager = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            ?: return null

        val location = locationManager.getLastKnownLocation(LocationManager.GPS_PROVIDER)
            ?: locationManager.getLastKnownLocation(LocationManager.NETWORK_PROVIDER)
            ?: return null

        return Triple(location.latitude, location.longitude, location.accuracy.toDouble())
    }

    @Serializable
    private data class UserPhone(
        val id: String,
        val phone: String? = null,
        @SerialName("display_name")
        val displayName: String? = null
    )
}
