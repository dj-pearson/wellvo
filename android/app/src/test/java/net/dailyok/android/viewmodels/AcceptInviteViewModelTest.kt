package net.dailyok.android.viewmodels

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class AcceptInviteViewModelTest {

    @Before
    fun setUp() = Dispatchers.setMain(UnconfinedTestDispatcher())

    @After
    fun tearDown() = Dispatchers.resetMain()

    private val token = "ab".repeat(32)
    private val viewerInvite = """{"role":"viewer","owner_name":"Sam","checkin_time":null}"""
    private val joined = """{"success":true,"family_id":"f1","role":"viewer","checkin_time":null}"""

    private fun refused(reason: String) =
        """{"role":"receiver","owner_name":"Sam","checkin_time":"08:00:00","refusal":{"error":"Because $reason.","reason":"$reason"}}"""

    private fun backend(preview: String = viewerInvite, previewStatus: Int = 200, join: String = joined, joinStatus: Int = 200) =
        FakeBackend { call ->
            if (call.function == "preview-invite") json(preview, previewStatus) else json(join, joinStatus)
        }

    private suspend fun AcceptInviteViewModel.settled() = withTimeout(20_000) {
        state.first {
            it !is AcceptInviteState.Checking && (it as? AcceptInviteState.EnterCode)?.isLoading != true &&
                (it as? AcceptInviteState.Ask)?.isLoading != true
        }
    }

    @Test
    fun `a link asks first, and joins only when accepted`() = runBlocking {
        val backend = backend()
        val vm = AcceptInviteViewModel(ApiService(backend.client))
        vm.openLink(token)
        val ask = vm.settled() as AcceptInviteState.Ask
        assertEquals("Sam", ask.invite.ownerName)
        assertEquals(listOf("preview-invite"), backend.calls.map { it.function })
        assertEquals(token, backend.calls[0].json["token"]!!.jsonPrimitive.content)

        vm.accept()
        assertEquals(AcceptInviteState.Joined(ask.invite), vm.settled())
        val accept = backend.callsTo("invite-receiver").single().json
        assertEquals(listOf("accept", token, "true"), listOf("action", "token", "accepts_viewer").map { accept[it]!!.jsonPrimitive.content })
    }

    @Test
    fun `saying not now joins nothing`() = runBlocking {
        val backend = backend()
        val vm = AcceptInviteViewModel(ApiService(backend.client))
        vm.openLink(token)
        vm.settled()
        vm.dismiss()
        vm.accept()
        vm.retry()
        assertEquals(AcceptInviteState.Hidden, vm.state.value)
        assertEquals(listOf("preview-invite"), backend.calls.map { it.function })
    }

    @Test
    fun `a code asks too, and is redeemed as a code`() = runBlocking {
        val backend = backend()
        val vm = AcceptInviteViewModel(ApiService(backend.client))
        vm.enterCode()
        vm.updateCode("12345")
        vm.submitCode()
        assertTrue("five digits are not sent", backend.calls.isEmpty())
        vm.updateCode("123456")
        vm.submitCode()
        assertTrue(vm.settled() is AcceptInviteState.Ask)
        assertTrue(backend.callsTo("redeem-code").isEmpty())
        vm.accept()
        assertTrue(vm.settled() is AcceptInviteState.Joined)
        assertEquals("123456", backend.callsTo("redeem-code").single().json["code"]!!.jsonPrimitive.content)
    }

    @Test
    fun `an invite to check in is refused with the reason when they check in elsewhere`() = runBlocking {
        for (open in listOf<(AcceptInviteViewModel) -> Unit>(
            { it.openLink(token) }, { it.enterCode(); it.updateCode("123456"); it.submitCode() }
        )) {
            val backend = backend(preview = refused("already_checks_in"))
            val vm = AcceptInviteViewModel(ApiService(backend.client))
            open(vm)
            assertEquals(AcceptInviteState.Stopped("Because already_checks_in.", canRetry = false), vm.settled())
            vm.accept()
            assertEquals(1, backend.calls.size)
        }
    }

    @Test
    fun `the link to a family they are in only opens the app, but its code gets an answer`() = runBlocking {
        val vm = AcceptInviteViewModel(ApiService(backend(preview = refused("already_member")).client))
        vm.openLink(token)
        assertEquals(AcceptInviteState.Hidden, vm.settled())
        vm.enterCode()
        vm.updateCode("123456")
        vm.submitCode()
        assertEquals(AcceptInviteState.Stopped("Because already_member.", canRetry = false), vm.settled())
    }

    @Test
    fun `what the server says about a bad invite is shown, and a server that can't answer yet can be tried again`() = runBlocking {
        val expired = AcceptInviteViewModel(ApiService(backend("""{"error":"This link has expired"}""", 400).client))
        expired.openLink(token)
        assertEquals(AcceptInviteState.Stopped("This link has expired", canRetry = false), expired.settled())

        val old = AcceptInviteViewModel(ApiService(backend("""{"error":"Not found"}""", 404).client))
        old.openLink(token)
        val stopped = old.settled() as AcceptInviteState.Stopped
        assertTrue(stopped.canRetry && "Not found" !in stopped.message)

        val wrong = AcceptInviteViewModel(ApiService(backend("""{"error":"Wrong code"}""", 400).client))
        wrong.enterCode()
        wrong.updateCode("123456")
        wrong.submitCode()
        assertEquals(AcceptInviteState.EnterCode("123456", error = "Wrong code"), wrong.settled())
    }

    @Test
    fun `a refusal while joining ends it, and an earlier join that got through counts`() = runBlocking {
        suspend fun acceptWith(status: Int): AcceptInviteState {
            val vm = AcceptInviteViewModel(ApiService(backend(join = """{"error":"Full"}""", joinStatus = status).client))
            vm.openLink(token)
            vm.settled()
            vm.accept()
            return vm.settled()
        }
        assertEquals(AcceptInviteState.Stopped("Full", canRetry = false), acceptWith(403))
        assertTrue(acceptWith(409) is AcceptInviteState.Joined)
        assertTrue((acceptWith(429) as AcceptInviteState.Ask).error == "Full")
    }

    @Test
    fun `an invite for something this app doesn't know is not accepted`() = runBlocking {
        val vm = AcceptInviteViewModel(ApiService(backend(preview = """{"role":"nurse"}""").client))
        vm.openLink(token)
        assertTrue(vm.settled() is AcceptInviteState.Stopped)
    }
}
