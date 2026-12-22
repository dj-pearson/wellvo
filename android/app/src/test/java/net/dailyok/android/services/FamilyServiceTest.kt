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
}
