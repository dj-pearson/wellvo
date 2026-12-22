package net.dailyok.android.services

import kotlinx.coroutines.runBlocking
import net.dailyok.android.data.models.UserRole
import net.dailyok.android.network.ApiService
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FamilyServiceTest {

    // The database can gain columns the app has never heard of, such as
    // families.mode (00065). The row must still load.
    @Test
    fun `a family with an unknown column still loads`() = runBlocking {
        val member = """{"id":"m1","family_id":"f1","user_id":"owner-1","role":"owner","status":"active",
            "invited_at":null,"joined_at":"2026-01-01T00:00:00Z"}"""
        val family = """{"id":"f1","name":"Sam","owner_id":"owner-1","mode":"solo","subscription_tier":"free",
            "subscription_status":"active","max_receivers":1,"max_viewers":0,"created_at":"2026-01-01T00:00:00Z"}"""
        val backend = FakeBackend("owner-1") { call ->
            when {
                call.path.endsWith("/family_members") -> json("[$member]")
                call.request.headers["Accept"]?.contains("vnd.pgrst.object") == true -> json(family)
                else -> json("[$family]")
            }
        }
        val service = FamilyService(backend.client, ApiService(backend.client))

        assertEquals("Sam", service.getFamily("owner-1")?.name)
        // Nobody is listed as a receiver, which the dashboard shows as "none yet".
        assertTrue(service.getFamilyMembers("f1").none { it.role == UserRole.Receiver })
    }

    /** The home screen and the family it shows must be the same one. */
    @Test
    fun `their own family comes first, then the one they check in to, then one they watch`() = runBlocking {
        fun member(family: String, role: String) =
            """{"id":"m-$family","family_id":"$family","user_id":"u","role":"$role","status":"active","joined_at":null}"""
        fun family(id: String) = """{"id":"$id","name":"$id","owner_id":"o","subscription_tier":"free",
            "subscription_status":"active","max_receivers":1,"max_viewers":0,"created_at":"2026-01-01T00:00:00Z"}"""
        suspend fun opened(owns: Boolean, vararg memberships: String) = FakeBackend("u") { call ->
            val query = call.request.url.parameters
            when {
                call.path.endsWith("/family_members") -> json(memberships.joinToString(",", "[", "]"))
                query["owner_id"] != null -> json(if (owns) "[${family("own")}]" else "[]")
                else -> json("[${family(query["id"]!!.removePrefix("eq."))}]")
            }
        }.let { FamilyService(it.client, ApiService(it.client)).getFamily("u")?.name }

        // The one they watch was joined first.
        assertEquals("own", opened(true, member("watched", "viewer")))
        assertEquals("checks-in", opened(false, member("watched", "viewer"), member("checks-in", "receiver")))
        assertEquals("watched", opened(false, member("watched", "viewer"), member("later", "viewer")))
        assertEquals(null, opened(false))
    }
}
