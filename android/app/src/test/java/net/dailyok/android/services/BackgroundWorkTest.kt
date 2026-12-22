package net.dailyok.android.services

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.BatteryManager
import androidx.startup.AppInitializer
import androidx.startup.InitializationProvider
import androidx.startup.Initializer
import androidx.test.core.app.ApplicationProvider
import androidx.work.ListenableWorker
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerFactory
import androidx.work.WorkerParameters
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.DailyOKApplication
import net.dailyok.android.data.models.UserRole
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.util.SecureStorage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** Which reports run for whom, on a real (test-mode) WorkManager. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class BackgroundWorkTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val storage = SecureStorage(context.getSharedPreferences("test", Context.MODE_PRIVATE))
    private val location = LocationService(context)
    private val reporting = BackgroundReporting(context, location, storage)
    private var respond: suspend MockRequestHandleScope.(FakeBackend.Call) -> HttpResponseData =
        { json("""{"success":true}""") }
    private val backend = FakeBackend { respond(it) }
    private val api = ApiService(backend.client)

    @Before
    fun setUp() = WorkManagerTestInitHelper.initializeTestWorkManager(context)

    private fun isScheduled(name: String) = WorkManager.getInstance(context).getWorkInfosForUniqueWork(name).get()
        .any { it.state == WorkInfo.State.ENQUEUED || it.state == WorkInfo.State.RUNNING }

    private val heartbeat get() = isScheduled(HeartbeatWorker.WORK_NAME)
    private val locationReport get() = isScheduled(LocationReportWorker.WORK_NAME)

    private fun grantBackgroundLocation() =
        shadowOf(context as android.app.Application).grantPermissions(Manifest.permission.ACCESS_BACKGROUND_LOCATION)

    @Test
    fun `a receiver gets a heartbeat and signing out stops it`() {
        reporting.onRoleKnown(UserRole.Receiver)
        assertTrue(heartbeat)
        assertFalse("location needs its own opt-in", locationReport)

        reporting.stop()
        assertFalse(heartbeat)
    }

    @Test
    fun `nobody else gets a heartbeat`() {
        for (role in listOf(UserRole.Owner, UserRole.Viewer, null)) {
            reporting.onRoleKnown(UserRole.Receiver)
            reporting.onRoleKnown(role)
            assertFalse("role $role", heartbeat)
        }
    }

    @Test
    fun `location needs both the opt-in and the permission`() {
        reporting.onReceiverSettings("f1", locationTrackingEnabled = true)
        assertFalse("not permitted", locationReport)

        grantBackgroundLocation()
        reporting.onReceiverSettings("f1", locationTrackingEnabled = false)
        assertFalse("not opted in", locationReport)

        reporting.onReceiverSettings("f1", locationTrackingEnabled = true)
        assertTrue(locationReport)
        assertEquals("f1", storage.load(SecureStorage.FAMILY_ID))

        reporting.onReceiverSettings("f1", locationTrackingEnabled = false)
        assertFalse("turned off", locationReport)
    }

    @Test
    fun `signing out stops location reports`() {
        grantBackgroundLocation()
        reporting.onReceiverSettings("f1", locationTrackingEnabled = true)
        assertTrue(locationReport)

        runBlocking { AuthService(backend.client, storage, reporting).signOut() }

        assertFalse(locationReport)
        assertEquals(null, storage.load(SecureStorage.FAMILY_ID))
    }

    private val queue = mockk<OfflineCheckInService>(relaxed = true)

    private fun runHeartbeat() = runBlocking {
        TestListenableWorkerBuilder<HeartbeatWorker>(context).setWorkerFactory(object : WorkerFactory() {
            override fun createWorker(c: Context, name: String, params: WorkerParameters) =
                HeartbeatWorker(c, params, api) { queue }
        }).build().doWork()
    }

    @Test
    fun `the heartbeat sends the battery as a fraction and flushes the queue`() {
        context.sendStickyBroadcast(
            Intent(Intent.ACTION_BATTERY_CHANGED).putExtra(BatteryManager.EXTRA_LEVEL, 42).putExtra(BatteryManager.EXTRA_SCALE, 100)
        )

        assertEquals(ListenableWorker.Result.success(), runHeartbeat())

        // The server answers 400 to anything outside 0..1.
        assertEquals(0.42, backend.callsTo("heartbeat").single().json["battery_level"]!!.jsonPrimitive.double, 1e-9)
        coVerify { queue.syncPendingCheckIns() }
    }

    @Test
    fun `a broken queue does not stop the heartbeat`() {
        coEvery { queue.syncPendingCheckIns() } throws IllegalStateException("queue unreadable")

        assertEquals(ListenableWorker.Result.success(), runHeartbeat())
        assertEquals(1, backend.callsTo("heartbeat").size)
    }

    @Test
    fun `a heartbeat retries an outage but not a refusal`() {
        respond = { json("""{"error":"down"}""", 503) }
        assertEquals(ListenableWorker.Result.retry(), runHeartbeat())

        respond = { json("""{"error":"no"}""", 403) }
        assertEquals(ListenableWorker.Result.failure(), runHeartbeat())
    }

    @Test
    fun `location reports stop when the family turns them off`() {
        grantBackgroundLocation()
        reporting.onReceiverSettings("f1", locationTrackingEnabled = true)
        respond = { json("""{"error":"Location tracking is not enabled"}""", 400) }
        val here = mockk<LocationService> {
            every { hasBackgroundLocationPermission() } returns true
            coEvery { getCurrentLocation() } returns DailyOKLocation(1.0, 2.0, 3.0)
        }

        val result = runBlocking {
            TestListenableWorkerBuilder<LocationReportWorker>(context).setWorkerFactory(object : WorkerFactory() {
                override fun createWorker(c: Context, name: String, params: WorkerParameters) =
                    LocationReportWorker(c, params, here, api, storage)
            }).build().doWork()
        }

        assertEquals(ListenableWorker.Result.failure(), result)
        assertEquals("f1", backend.callsTo("report-location").single().json["family_id"]!!.jsonPrimitive.content)
        assertFalse(locationReport)
    }

    /** The app's own Hilt graph: @HiltWorker classes can't start without all of this. */
    @Test
    @Config(sdk = [34], application = DailyOKApplication::class)
    fun `WorkManager builds the workers through Hilt`() {
        val app = context as DailyOKApplication
        // On a phone androidx.startup runs this before the app; Robolectric doesn't.
        @Suppress("UNCHECKED_CAST")
        val settings = Class.forName("com.russhwolf.settings.SettingsInitializer") as Class<Initializer<Any>>
        AppInitializer.getInstance(app).initializeComponent(settings)

        val worker = TestListenableWorkerBuilder<HeartbeatWorker>(app).setWorkerFactory(app.workerFactory).build()
        assertTrue(worker is HeartbeatWorker)

        // Its encrypted storage needs the device keystore, which isn't here, so
        // look for the registration. An unregistered worker is quietly skipped.
        val factories = app.workerFactory.javaClass.getDeclaredField("mWorkerFactories")
            .apply { isAccessible = true }.get(app.workerFactory) as Map<*, *>
        assertTrue(LocationReportWorker::class.java.name in factories)

        assertTrue(app.workManagerConfiguration.workerFactory === app.workerFactory)
        val startup = app.packageManager.getProviderInfo(
            ComponentName(app, InitializationProvider::class.java), PackageManager.GET_META_DATA
        ).metaData
        assertFalse("androidx.work.WorkManagerInitializer" in startup.keySet())
    }
}
