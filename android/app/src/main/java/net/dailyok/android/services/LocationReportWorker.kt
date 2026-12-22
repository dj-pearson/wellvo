package net.dailyok.android.services

import android.content.Context
import net.dailyok.android.util.DebugLog as Log
import androidx.hilt.work.HiltWorker
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import dagger.assisted.Assisted
import dagger.assisted.AssistedInject
import net.dailyok.android.network.ApiService
import net.dailyok.android.network.DailyOKError
import net.dailyok.android.network.ReportLocationRequest
import net.dailyok.android.util.SecureStorage
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException

@HiltWorker
class LocationReportWorker @AssistedInject constructor(
    @Assisted context: Context,
    @Assisted workerParams: WorkerParameters,
    private val locationService: LocationService,
    private val apiService: ApiService,
    private val secureStorage: SecureStorage
) : CoroutineWorker(context, workerParams) {

    companion object {
        private const val TAG = "LocationReportWorker"
        internal const val WORK_NAME = "dailyok_location_report"

        fun schedule(context: Context) {
            val request = PeriodicWorkRequestBuilder<LocationReportWorker>(
                15, TimeUnit.MINUTES
            ).setConstraints(NEEDS_NETWORK).build()

            WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                WORK_NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                request
            )
            Log.d(TAG, "Location report worker scheduled")
        }

        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(WORK_NAME)
            Log.d(TAG, "Location report worker cancelled")
        }
    }

    override suspend fun doWork(): Result {
        if (!locationService.hasBackgroundLocationPermission()) {
            Log.w(TAG, "No background location permission, skipping")
            return Result.success()
        }

        val familyId = secureStorage.load(SecureStorage.FAMILY_ID)
        if (familyId == null) {
            Log.w(TAG, "No family ID available, skipping location report")
            return Result.success()
        }

        return try {
            val location = locationService.getCurrentLocation()
            if (location != null) {
                apiService.reportLocation(
                    ReportLocationRequest(
                        familyId = familyId,
                        latitude = location.latitude,
                        longitude = location.longitude,
                        accuracyMeters = location.accuracyMeters
                    )
                )
                Log.d(TAG, "Location reported successfully")
            } else {
                Log.w(TAG, "Could not get location")
            }
            Result.success()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(TAG, "Failed to report location", e)
            // 400: the family turned location off. 403: this phone left it. Stop
            // reading the location now rather than when the app is next opened.
            if (e is DailyOKError.Rejected && e.status in setOf(400, 403)) cancel(applicationContext)
            retryUnlessRefused(e)
        }
    }
}
