package net.dailyok.android.viewmodels

import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** What the waitlist sends, against the answers PostgREST gives for migration 00061. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class WaitlistViewModelTest {

    private var answer: suspend MockRequestHandleScope.() -> HttpResponseData = { json("", 201) }

    @Before
    fun setUp() = Dispatchers.setMain(Dispatchers.Unconfined)

    @After
    fun tearDown() = Dispatchers.resetMain()

    private fun backend(userId: String? = "u1") = FakeBackend(userId) { answer() }

    private fun WaitlistViewModel.joinAndWait(): WaitlistState {
        join()
        return runBlocking { withTimeout(10_000) { state.first { it != WaitlistState.Joining } } }
    }

    private fun viewModel(backend: FakeBackend) = WaitlistViewModel(backend.client, ApiService(backend.client))

    @Test
    fun `joining inserts one row for this person and asks for nothing back`() {
        val backend = backend()
        val viewModel = viewModel(backend)

        assertEquals(WaitlistState.Joined, viewModel.joinAndWait())
        viewModel.join()

        val call = backend.calls.single()
        assertEquals("POST", call.method)
        assertEquals("/rest/v1/android_owner_waitlist", call.path)
        assertTrue(call.body, call.body.trim('[', ']') == """{"user_id":"u1"}""")
        // Either would need read access, which clients don't have.
        val prefer = call.request.headers.getAll("Prefer").orEmpty().joinToString()
        assertFalse(prefer, "representation" in prefer || "resolution" in prefer)
        assertFalse("on_conflict" in call.request.url.toString())
    }

    @Test
    fun `someone already on the list is told they are on it`() {
        answer = { json("""{"code":"23505","message":"duplicate key value violates unique constraint","details":null,"hint":null}""", 409) }
        assertEquals(WaitlistState.Joined, viewModel(backend()).joinAndWait())
    }

    @Test
    fun `nothing else counts as joined, and trying again works`() {
        val backend = backend()
        val viewModel = viewModel(backend)
        listOf<suspend MockRequestHandleScope.() -> HttpResponseData>(
            { json("""{"code":"23503","message":"foreign key","details":null,"hint":null}""", 409) },
            { json("""{"code":"42501","message":"permission denied","details":null,"hint":null}""", 403) },
            { json("""{"code":"PGRST205","message":"no such table","details":null,"hint":null}""", 404) },
            { json("oops", 502) },
            { throw java.io.IOException("Network is unreachable") }
        ).forEach {
            answer = it
            assertEquals(WaitlistState.Failed, viewModel.joinAndWait())
        }

        answer = { json("", 201) }
        assertEquals(WaitlistState.Joined, viewModel.joinAndWait())
    }

    @Test
    fun `a signed-out person is not told they joined`() {
        val backend = backend(userId = null)
        assertEquals(WaitlistState.Failed, viewModel(backend).joinAndWait())
        assertTrue(backend.calls.isEmpty())
    }
}
