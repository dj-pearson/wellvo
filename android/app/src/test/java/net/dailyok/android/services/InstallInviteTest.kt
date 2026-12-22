package net.dailyok.android.services

import android.app.Application
import android.content.Context
import android.os.RemoteException
import androidx.test.core.app.ApplicationProvider
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerClient.InstallReferrerResponse
import com.android.installreferrer.api.InstallReferrerStateListener
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.util.SecureStorage
import net.dailyok.android.viewmodels.ReceiverOnboardingViewModel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog

/** The invite token a Play install link carries, from the Play Store to the server. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class InstallInviteTest {

    private val token = "0123456789abcdef".repeat(4)
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val storage = SecureStorage(context.getSharedPreferences("secure", Context.MODE_PRIVATE))
    private val clients = mutableListOf<InstallReferrerClient>()

    @After
    fun tearDown() = Dispatchers.resetMain()

    /** A Play Store that answers with [code] and [referrer]; no code means it never answers. */
    private fun play(code: Int?, referrer: () -> String? = { null }): () -> InstallReferrerClient = {
        mockk<InstallReferrerClient>(relaxed = true) {
            every { startConnection(any()) } answers {
                code?.let { firstArg<InstallReferrerStateListener>().onInstallReferrerSetupFinished(it) }
            }
            every { installReferrer } answers { mockk { every { installReferrer } returns referrer() } }
        }.also { clients += it }
    }

    /** What a new launch of the app sees: only what was stored survives. */
    private fun launch(play: () -> InstallReferrerClient) = InstallInvite(
        InstallReferrerReader(play), context.getSharedPreferences("plain", Context.MODE_PRIVATE), storage
    )

    @Test
    fun `an invite is offered until it is used, and never again`() = runTest {
        val play = play(InstallReferrerResponse.OK) { "invite_token=$token&utm_source=invite" }
        assertEquals(token, launch(play).pendingToken())
        // Closed while looking up the sign-in code.
        val next = launch(play)
        assertEquals(token, next.pendingToken())

        next.clear()

        assertNull(next.pendingToken())
        assertNull(launch(play).pendingToken())
        assertEquals("the Play Store is asked once per install", 1, clients.size)
        verify(exactly = 1) { clients.single().endConnection() }
    }

    @Test
    fun `signing out forgets the invite and does not bring it back`() = runTest {
        val play = play(InstallReferrerResponse.OK) { "invite_token=$token" }
        launch(play).pendingToken()

        storage.clear()

        assertNull(launch(play).pendingToken())
    }

    @Test
    fun `an install without a usable invite is not asked about again`() = runTest {
        val play = play(InstallReferrerResponse.OK) { "invite_token=<nope>" }
        assertNull(launch(play).pendingToken())
        assertNull(launch(play).pendingToken())
        assertEquals(1, clients.size)
    }

    @Test
    fun `a phone without the Play Store is asked once`() = runTest {
        val play = play(InstallReferrerResponse.FEATURE_NOT_SUPPORTED)
        assertNull(launch(play).pendingToken())
        assertNull(launch(play).pendingToken())
        assertEquals(1, clients.size)
    }

    @Test
    fun `a Play Store that does not answer is asked at the next launch`() = runTest {
        val refusesToBind = { mockk<InstallReferrerClient>(relaxed = true) { every { startConnection(any()) } throws SecurityException() } }
        val dies = play(InstallReferrerResponse.OK) { throw RemoteException() }
        listOf(play(InstallReferrerResponse.SERVICE_UNAVAILABLE), play(null), refusesToBind, dies)
            .forEach { assertNull(launch(it).pendingToken()) }

        assertEquals(token, launch(play(InstallReferrerResponse.OK) { "invite_token=$token" }).pendingToken())
    }

    @Test
    fun `the token goes to the server once and never to the log`() {
        Dispatchers.setMain(Dispatchers.Unconfined)
        ShadowLog.clear()
        var status = 500
        val backend = FakeBackend { call ->
            if (call.function != "invite-receiver") json("[]")
            else if (status == 200) json("""{"success":true,"family_id":"f1","role":"receiver","owner_name":"Sam"}""")
            else json("""{"error":"Invalid or expired invite"}""", status)
        }
        val invite = launch(play(InstallReferrerResponse.OK) { "invite_token=$token" })
        val viewModel = ReceiverOnboardingViewModel(backend.client, FamilyService(backend.client, ApiService(backend.client)))

        // Refused, then accepted.
        status = 400
        viewModel.acceptInvite(runBlocking { invite.pendingToken() }!!)
        runBlocking { withTimeout(10_000) { viewModel.uiState.first { it.joinFailed } } }
        status = 200
        viewModel.retryJoin()
        runBlocking { withTimeout(10_000) { viewModel.uiState.first { it.ownerName == "Sam" && !it.isLoading } } }
        invite.clear()

        val calls = backend.callsTo("invite-receiver")
        assertEquals(2, calls.size)
        assertEquals(token, calls.last().json["token"]?.jsonPrimitive?.content)
        assertNull(runBlocking { invite.pendingToken() })

        val logged = ShadowLog.getLogs().joinToString("\n") { "${it.tag} ${it.msg} ${it.throwable?.stackTraceToString()}" }
        assertFalse("the token was logged", token in logged)
        assertFalse(token in InstallReferrer.Read("invite_token=$token").toString())
        android.util.Log.d("test", token)
        assertTrue("this test sees the log", ShadowLog.getLogs().any { token in it.msg })
    }
}
