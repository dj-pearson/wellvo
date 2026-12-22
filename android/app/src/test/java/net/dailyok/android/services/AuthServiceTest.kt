package net.dailyok.android.services

import io.mockk.mockk
import kotlinx.coroutines.test.runTest
import net.dailyok.android.data.models.UserRole
import net.dailyok.android.testing.FakeBackend
import net.dailyok.android.testing.FakeBackend.Companion.json
import org.junit.Assert.assertEquals
import org.junit.Test

class AuthServiceTest {

    /** Any one membership used to do, so they could lose the check-in screen. */
    @Test
    fun `someone who checks in and also gets alerts opens the check-in screen`() = runTest {
        val backend = FakeBackend { call ->
            when {
                call.function != "family_members" -> json("[]")
                // Postgres sorts user_role as declared: owner, receiver, viewer.
                call.request.url.parameters["order"].orEmpty().startsWith("role.asc") -> json("""[{"role":"receiver"}]""")
                else -> json("""[{"role":"viewer"}]""")
            }
        }
        val auth = AuthService(backend.client, mockk(relaxed = true), mockk(relaxed = true))
        assertEquals(UserRole.Receiver, auth.currentMembershipRole())
    }
}
