package net.dailyok.android.services

import android.content.Context
import dagger.hilt.android.qualifiers.ApplicationContext
import net.dailyok.android.data.models.UserRole
import net.dailyok.android.util.SecureStorage
import javax.inject.Inject
import javax.inject.Singleton

/** Decides which background reports this phone sends, and stops them at sign-out. */
@Singleton
class BackgroundReporting @Inject constructor(
    @ApplicationContext private val context: Context,
    private val locationService: LocationService,
    private val secureStorage: SecureStorage
) {
    /** Only receivers are watched over. Null is a signed-in user with no family. */
    fun onRoleKnown(role: UserRole?) {
        if (role == UserRole.Receiver) HeartbeatWorker.schedule(context) else stop()
    }

    /** The receiver's settings loaded: location needs both the setting and the permission. */
    fun onReceiverSettings(familyId: String, locationTrackingEnabled: Boolean) {
        secureStorage.save(SecureStorage.FAMILY_ID, familyId)
        if (locationTrackingEnabled && locationService.hasBackgroundLocationPermission()) {
            LocationReportWorker.schedule(context)
        } else {
            LocationReportWorker.cancel(context)
        }
    }

    fun stop() {
        HeartbeatWorker.cancel(context)
        LocationReportWorker.cancel(context)
    }
}
