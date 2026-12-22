package net.dailyok.android.viewmodels

import androidx.lifecycle.viewModelScope
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.request.HttpResponseData
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import net.dailyok.android.services.AlertEmailService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import net.dailyok.android.testing.MainThreadRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

class AlertEmailViewModelTest {

    @get:Rule
    val mainThread = MainThreadRule()

    private var row = """[{"safety_alerts":false}]"""
    private var readStatus = 200
    private var saveStatus = 201
    private var account = """"email":"ann@example.com","email_confirmed_at":"2026-01-01T00:00:00Z""""

    /** The server answers a save once this is done. */
    private var saveAnswered = CompletableDeferred(Unit)

    private val backend = FakeBackend("owner-1") { call ->
        if (call.method == "POST") saveAnswered.await()
        answer(call)
    }

    private fun MockRequestHandleScope.answer(call: FakeBackend.Call): HttpResponseData = when {
        call.path.endsWith("/user") -> json("""{"id":"owner-1","aud":"authenticated",$account}""")
        call.method == "GET" -> json(row, readStatus)
        saveStatus < 300 -> json("", saveStatus)
        else -> json("""{"code":"XX000","message":"no"}""", saveStatus)
    }

    private val viewModel by lazy { mainThread.own(AlertEmailViewModel(AlertEmailService(backend.client))) }

    private suspend fun await(accept: (AlertEmailState) -> Boolean) = withTimeout(10_000) { viewModel.state.first(accept) }

    private suspend fun load(): AlertEmailState {
        viewModel.load()
        return await { it != AlertEmailState.Checking }
    }

    private suspend fun set(isOn: Boolean): AlertEmailState {
        viewModel.setOn(isOn)
        assertEquals("Moves at once", isOn, (viewModel.state.value as AlertEmailState.Ready).isOn)
        return await { it is AlertEmailState.Ready && !it.isSaving }
    }

    /** Loads and waits until that load is over, whatever it did. */
    private suspend fun reload() {
        val scope = viewModel.viewModelScope.coroutineContext.job
        val running = scope.children.toSet()
        viewModel.load()
        withTimeout(10_000) { (scope.children.toSet() - running).joinAll() }
    }

    private fun saves() = backend.calls.filter { it.method == "POST" }

    @Test
    fun `it reads the choice and the confirmed address`() = runBlocking {
        row = """[{"safety_alerts":true}]"""
        assertEquals(AlertEmailState.Ready(isOn = true, address = "ann@example.com"), load())
        assertEquals("eq.owner-1", backend.callsTo("email_preferences").single().request.url.parameters["user_id"])
    }

    @Test
    fun `no row means off`() = runBlocking {
        row = "[]"
        assertEquals(AlertEmailState.Ready(isOn = false, address = "ann@example.com"), load())
    }

    @Test
    fun `a change is saved without touching the other category`() = runBlocking {
        load()
        assertEquals(AlertEmailState.Ready(isOn = true, address = "ann@example.com"), set(true))
        val save = saves().single()
        assertEquals("user_id", save.request.url.parameters["on_conflict"])
        assertTrue(save.request.headers["Prefer"]!!.contains("resolution=merge-duplicates"))
        val sent = Json.parseToJsonElement(save.body).jsonArray.single().jsonObject
        assertEquals(setOf("user_id", "safety_alerts", "updated_at"), sent.keys)
        assertTrue(sent["safety_alerts"]!!.jsonPrimitive.boolean)
    }

    @Test
    fun `a failed save puts the switch back and says so`() = runBlocking {
        load()
        saveStatus = 500
        assertEquals(AlertEmailState.Ready(isOn = false, address = "ann@example.com", saveFailed = true), set(true))
        saveStatus = 201
        assertEquals(AlertEmailState.Ready(isOn = true, address = "ann@example.com"), set(true))
    }

    @Test
    fun `coming back to the app during a save does not undo it`() = runBlocking {
        load()
        saveAnswered = CompletableDeferred()
        viewModel.setOn(true)
        reload()
        assertEquals(
            AlertEmailState.Ready(isOn = true, address = "ann@example.com", isSaving = true),
            viewModel.state.value
        )
        saveAnswered.complete(Unit)
        assertEquals(
            AlertEmailState.Ready(isOn = true, address = "ann@example.com"),
            await { it is AlertEmailState.Ready && !it.isSaving }
        )
    }

    @Test
    fun `the message about a failed save goes once the server turns out to have it`() = runBlocking {
        load()
        saveStatus = 500
        set(true)
        reload()
        assertEquals(AlertEmailState.Ready(isOn = false, address = "ann@example.com", saveFailed = true), viewModel.state.value)

        // The save arrived after all; only its answer was lost.
        row = """[{"safety_alerts":true}]"""
        reload()
        assertEquals(AlertEmailState.Ready(isOn = true, address = "ann@example.com"), viewModel.state.value)
    }

    @Test
    fun `an address that is missing or not confirmed is none`() = runBlocking {
        for (user in listOf(
            """"phone":"15005550110","email":"","email_confirmed_at":null""",
            """"phone":"15005550110","confirmed_at":"2026-01-01T00:00:00Z","email":"ann@example.com""""
        )) {
            account = user
            viewModel.load()
            val state = await { it is AlertEmailState.Ready && it.address == null } as AlertEmailState.Ready
            assertFalse(state.canChange)
        }
        viewModel.setOn(true)
        assertTrue(saves().isEmpty())

        row = """[{"safety_alerts":true}]"""
        viewModel.load()
        await { it is AlertEmailState.Ready && it.isOn }
        assertEquals("Turning it off still works", AlertEmailState.Ready(isOn = false, address = null), set(false))
    }

    @Test
    fun `a missing table hides the switch`() = runBlocking {
        row = """{"code":"PGRST205","message":"Could not find the table 'public.email_preferences' in the schema cache"}"""
        readStatus = 404
        assertEquals(AlertEmailState.Unavailable, load())
    }

    @Test
    fun `a setting that cannot be read is not shown as off`() = runBlocking {
        row = """{"code":"XX000","message":"no"}"""
        readStatus = 500
        assertEquals(AlertEmailState.Failed, load())
    }
}
