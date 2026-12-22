package net.dailyok.android.services

import android.content.Context
import net.dailyok.android.util.DebugLog as Log
import androidx.hilt.work.HiltWorker
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ListenableWorker
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import dagger.Lazy
import dagger.assisted.Assisted
import dagger.assisted.AssistedInject
import net.dailyok.android.BuildConfig
import net.dailyok.android.network.ApiService
import net.dailyok.android.network.DailyOKError
import net.dailyok.android.network.HeartbeatRequest
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException

internal val NEEDS_NETWORK = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

/** Asking again soon can't change a refusal, so that waits for the next period. */
internal fun retryUnlessRefused(e: Exception): ListenableWorker.Result =
    if (e is DailyOKError.Auth || e is DailyOKError.Rejected) ListenableWorker.Result.failure()
    else ListenableWorker.Result.retry()

@HiltWorker
class HeartbeatWorker @AssistedInject constructor(
    @Assisted context: Context,
    @Assisted workerParams: WorkerParameters,
    private val apiService: ApiService,
    // Lazy: opening the encrypted queue must not be able to stop the heartbeat.
    private val offlineCheckInService: Lazy<OfflineCheckInService>
) : CoroutineWorker(context, workerParams) {

    companion object {
        private const val TAG = "HeartbeatWorker"
        internal const val WORK_NAME = "dailyok_heartbeat"

        fun schedule(context: Context) {
            val request = PeriodicWorkRequestBuilder<HeartbeatWorker>(
                15, TimeUnit.MINUTES
            ).setConstraints(NEEDS_NETWORK).build()

            WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                WORK_NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                request
            )
            Log.d(TAG, "Heartbeat worker scheduled")
        }

        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(WORK_NAME)
            Log.d(TAG, "Heartbeat worker cancelled")
        }
    }

    override suspend fun doWork(): Result {
        // A check-in saved with no signal goes out even if the app is never reopened.
        try {
            offlineCheckInService.get().syncPendingCheckIns()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            Log.e(TAG, "Offline check-ins not synced", e)
        }

        return try {
            val batteryLevel = CheckInService.getBatteryLevel(applicationContext)
            apiService.heartbeat(
                HeartbeatRequest(
                    batteryLevel = batteryLevel,
                    appVersion = BuildConfig.VERSION_NAME
                )
            )
            Log.d(TAG, "Heartbeat sent: battery=$batteryLevel, version=${BuildConfig.VERSION_NAME}")
            Result.success()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Heartbeat failed", e)
            retryUnlessRefused(e)
        }
    }
}
