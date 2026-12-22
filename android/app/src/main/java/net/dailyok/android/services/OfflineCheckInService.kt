package net.dailyok.android.services

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import net.dailyok.android.data.OfflineCheckIn
import net.dailyok.android.data.OfflineCheckInDao
import net.dailyok.android.network.DailyOKError
import net.dailyok.android.util.DebugLog as Log
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class OfflineCheckInService @Inject constructor(
    @ApplicationContext private val context: Context,
    private val offlineCheckInDao: OfflineCheckInDao,
    private val checkInService: CheckInService
) {
    private val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.IO + CoroutineExceptionHandler { _, e ->
            // An unreadable queue must not take the check-in screen down with it.
            Log.e("OfflineCheckInService", "Offline queue unavailable", e)
        }
    )

    /** Reconnecting and opening the home screen both sync; two at once would send a row twice. */
    private val syncMutex = Mutex()

    /** Held from read to publish, or a slow early read could overwrite a newer count. */
    private val countMutex = Mutex()

    private val _isOffline = MutableStateFlow(false)
    val isOffline: StateFlow<Boolean> = _isOffline.asStateFlow()

    private val _pendingOfflineCount = MutableStateFlow(0)
    val pendingOfflineCount: StateFlow<Int> = _pendingOfflineCount.asStateFlow()

    private val connectivityManager =
        context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            _isOffline.value = false
            scope.launch { syncPendingCheckIns() }
        }

        override fun onLost(network: Network) {
            _isOffline.value = !hasNetworkConnectivity()
        }

        override fun onCapabilitiesChanged(
            network: Network,
            capabilities: NetworkCapabilities
        ) {
            val hasInternet = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            _isOffline.value = !hasInternet
        }
    }

    init {
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        connectivityManager.registerNetworkCallback(request, networkCallback)
        _isOffline.value = !hasNetworkConnectivity()
        scope.launch { refreshPendingCount() }
    }

    /** Asked at the moment of sending; [isOffline] follows callbacks and can lag. */
    fun hasNetworkConnectivity(): Boolean {
        val network = connectivityManager.activeNetwork ?: return false
        val capabilities = connectivityManager.getNetworkCapabilities(network) ?: return false
        return capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    }

    /**
     * Send a check-in, or save it on this phone when there is no connection.
     * Returns true when the server has it and false when it is queued. Any other
     * failure is thrown: the caller must not call it saved.
     */
    suspend fun performCheckIn(
        familyId: String,
        receiverId: String,
        requestId: String? = null,
        mood: String? = null,
        source: String = "app",
        slotKey: String? = null
    ): Boolean {
        if (!hasNetworkConnectivity()) {
            queueCheckIn(familyId, receiverId, mood, source, slotKey)
            return false
        }
        return try {
            checkInService.checkIn(
                familyId = familyId,
                receiverId = receiverId,
                requestId = requestId,
                mood = mood,
                source = source,
                slotKey = slotKey
            )
            true
        } catch (e: DailyOKError.Offline) {
            queueCheckIn(familyId, receiverId, mood, source, slotKey)
            false
        } catch (e: DailyOKError.Network) {
            queueCheckIn(familyId, receiverId, mood, source, slotKey)
            false
        }
    }

    private suspend fun queueCheckIn(
        familyId: String,
        receiverId: String,
        mood: String?,
        source: String,
        slotKey: String?
    ) {
        // One row per window per day, as on iOS. Two taps for the same window are
        // a duplicate; taps for two windows are two check-ins and both must go.
        if (queuedToday(familyId, receiverId).any { it.slotKey == slotKey }) return
        val offlineCheckIn = OfflineCheckIn(
            id = UUID.randomUUID().toString(),
            familyId = familyId,
            receiverId = receiverId,
            mood = mood,
            source = source,
            createdAt = System.currentTimeMillis(),
            synced = false,
            slotKey = slotKey
        )
        offlineCheckInDao.insert(offlineCheckIn)
        refreshPendingCount()
    }

    /** Whether a check-in this receiver made today is still waiting to be sent. */
    suspend fun hasQueuedToday(familyId: String, receiverId: String): Boolean =
        queuedToday(familyId, receiverId).isNotEmpty()

    private suspend fun queuedToday(familyId: String, receiverId: String): List<OfflineCheckIn> {
        val zone = ZoneId.systemDefault()
        val today = LocalDate.now(zone)
        return offlineCheckInDao.getUnsynced().filter {
            it.familyId == familyId && it.receiverId == receiverId &&
                Instant.ofEpochMilli(it.createdAt).atZone(zone).toLocalDate() == today
        }
    }

    suspend fun syncPendingCheckIns() = syncMutex.withLock {
        // Anything past the replay window will never be sent, so stop carrying
        // it — and stop counting it as pending.
        offlineCheckInDao.deleteOlderThan(System.currentTimeMillis() - MAX_REPLAY_AGE_MS)

        // The server records for whoever is signed in, so another account's rows
        // wait for that account. No session yet: the next trigger tries again.
        val userId = checkInService.currentUserId()
        val unsynced = offlineCheckInDao.getUnsynced().filter { it.receiverId == userId }
        for (checkIn in unsynced) {
            try {
                // Intentionally pass requestId=null — the local row's UUID
                // doesn't match any checkin_requests row on the server, so
                // letting the edge function look up (or skip) via
                // receiver_id + family_id is the correct path.
                checkInService.checkIn(
                    familyId = checkIn.familyId,
                    receiverId = checkIn.receiverId,
                    requestId = null,
                    mood = checkIn.mood,
                    source = checkIn.source,
                    // The moment the receiver actually tapped (US-IOS147).
                    // Without it the server stamps now(), so a check-in queued
                    // on Monday and synced on Thursday becomes a Thursday
                    // check-in nobody made — and the owner's dashboard reads
                    // "checked in today" for someone who has not touched their
                    // phone in three days. A check-in whose local day is over
                    // is recorded as a backfill: it repairs history without
                    // clearing today's pending request or standing down today's
                    // escalation.
                    occurredAt = Instant.ofEpochMilli(checkIn.createdAt).toString(),
                    // The window it answered, not the one open now. Null for a
                    // one-window day and for rows queued before the column existed.
                    slotKey = checkIn.slotKey
                )
                // Delete rather than flag: nothing reads a synced row.
                offlineCheckInDao.deleteById(checkIn.id)
            } catch (e: Exception) {
                if (e is DailyOKError.Rejected && e.status in PERMANENT_REJECTIONS) {
                    // The answer will never change, and keeping the row would
                    // hold up every check-in queued after it.
                    offlineCheckInDao.deleteById(checkIn.id)
                    continue
                }
                // Will retry on next sync
                break
            }
        }
        refreshPendingCount()
    }

    companion object {
        /**
         * How far back a queued check-in may be replayed. Must equal
         * OCCURRED_AT_MAX_AGE_MS in edge-functions/shared/checkin-time.ts and
         * OfflineCheckInService.maxReplayAge on iOS: past this bound the server
         * stops honouring the client timestamp and falls back to now(), which
         * is precisely the false-"today" this field exists to prevent.
         */
        const val MAX_REPLAY_AGE_MS: Long = 7L * 24 * 60 * 60 * 1000

        /** SyncDisposition.permanentRejectionStatuses on iOS. */
        private val PERMANENT_REJECTIONS = setOf(400, 403, 404, 409, 410, 422)
    }

    private suspend fun refreshPendingCount() = countMutex.withLock {
        _pendingOfflineCount.value = offlineCheckInDao.getUnsynced().size
    }
}
