package net.dailyok.android.testing

import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.Auth
import io.github.jan.supabase.auth.MemoryCodeVerifierCache
import io.github.jan.supabase.auth.MemorySessionManager
import io.github.jan.supabase.auth.user.UserInfo
import io.github.jan.supabase.auth.user.UserSession
import io.github.jan.supabase.createSupabaseClient
import io.github.jan.supabase.functions.Functions
import io.github.jan.supabase.postgrest.Postgrest
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import java.util.concurrent.CopyOnWriteArrayList

/**
 * A real Supabase client over a scripted HTTP engine, so tests see the requests
 * the app puts on the wire rather than a copy of the code that builds them.
 */
class FakeBackend(
    userId: String? = "receiver-1",
    private val handler: suspend MockRequestHandleScope.(Call) -> HttpResponseData = { json("""{"success":true}""") }
) {
    data class Call(val path: String, val method: String, val token: String?, val body: String, val request: HttpRequestData) {
        val function: String get() = path.substringAfterLast('/')
        val json: JsonObject get() = Json.parseToJsonElement(body).jsonObject
    }

    val calls = CopyOnWriteArrayList<Call>()

    fun callsTo(function: String) = calls.filter { it.function == function }

    val client: SupabaseClient = createSupabaseClient("https://db.test", "anon-key") {
        httpEngine = MockEngine { request ->
            val call = Call(
                path = request.url.encodedPath,
                method = request.method.value,
                token = request.headers[HttpHeaders.Authorization]?.removePrefix("Bearer "),
                body = request.body.toByteArray().decodeToString(),
                request = request
            )
            calls += call
            handler(call)
        }
        install(Auth) {
            enableLifecycleCallbacks = false
            alwaysAutoRefresh = false
            sessionManager = MemorySessionManager(userId?.let(::session))
            codeVerifierCache = MemoryCodeVerifierCache()
        }
        install(Postgrest)
        install(Functions) { customUrl = "https://functions.test" }
    }

    companion object {
        const val USER_TOKEN = "user-token"

        fun session(userId: String) = UserSession(
            accessToken = USER_TOKEN,
            refreshToken = "refresh",
            expiresIn = 3600,
            tokenType = "bearer",
            user = UserInfo(id = userId, aud = "authenticated")
        )

        fun MockRequestHandleScope.json(body: String, status: Int = 200): HttpResponseData =
            respond(body, HttpStatusCode.fromValue(status), headersOf(HttpHeaders.ContentType, "application/json"))
    }
}
