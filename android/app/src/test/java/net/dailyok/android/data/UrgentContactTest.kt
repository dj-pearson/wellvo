package net.dailyok.android.data

import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.test.runTest
import net.dailyok.android.data.models.AppUser
import net.dailyok.android.data.models.FamilyMember
import net.dailyok.android.data.models.MemberStatus
import net.dailyok.android.data.models.UrgentContact
import net.dailyok.android.data.models.UserRole
import net.dailyok.android.network.DailyOKError
import net.dailyok.android.services.FamilyService
import net.dailyok.android.services.UrgentContacts
import net.dailyok.android.util.SecureStorage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class UrgentContactTest {

    private fun member(id: String, role: UserRole, phone: String?, status: MemberStatus = MemberStatus.Active) =
        FamilyMember(id, "f1", id, role, status, user = AppUser(id, phone = phone, displayName = id, role = role,
            timezone = "UTC", createdAt = "", updatedAt = ""))

    private fun choose(vararg members: FamilyMember) = UrgentContact.choose(members.toList(), "me")

    @Test
    fun `the owner comes first, then a viewer with a number`() {
        val viewer = member("viewer", UserRole.Viewer, "+1 (212) 555-0100")
        assertEquals("owner", choose(viewer, member("owner", UserRole.Owner, "+12125550101"))?.name)
        assertEquals("viewer", choose(member("owner", UserRole.Owner, null), viewer)?.name)
        assertEquals("viewer", choose(member("owner", UserRole.Owner, "none"), viewer)?.name)
    }

    @Test
    fun `not me, another receiver, or someone who left`() {
        assertNull(
            choose(
                member("me", UserRole.Owner, "+12125550100"),
                member("other", UserRole.Receiver, "+12125550101"),
                member("left", UserRole.Viewer, "+12125550102", MemberStatus.Deactivated),
                member("invited", UserRole.Viewer, "+12125550103", MemberStatus.Invited)
            )
        )
    }

    @Test
    fun `only digits and a plus are dialled`() {
        assertEquals("+12125550100", UrgentContact.dialable("+1 (212) 555-0100"))
        assertNull(UrgentContact.dialable("+"))
        assertNull(UrgentContact.dialable("unknown"))
    }

    @Test
    fun `the number is still there with no connection, and gone when the family has none`() = runTest {
        val saved = mutableMapOf<String, String>()
        val storage = mockk<SecureStorage> {
            every { save(any(), any()) } answers { saved[firstArg()] = secondArg() }
            every { load(any()) } answers { saved[firstArg()] }
            every { delete(any()) } answers { saved.remove(firstArg()); Unit }
        }
        var answer: () -> List<FamilyMember> = { listOf(member("owner", UserRole.Owner, "+12125550101")) }
        val family = mockk<FamilyService> { io.mockk.coEvery { getFamilyMembers("f1") } answers { answer() } }
        val contacts = UrgentContacts(family, storage)
        val owner = UrgentContact("owner", "+12125550101")

        assertEquals(owner, contacts.refresh("f1", "me"))
        answer = { throw DailyOKError.Offline() }
        assertEquals(owner, contacts.refresh("f1", "me"))
        assertEquals(owner, UrgentContacts(family, storage).saved("me"))
        assertNull("another account on this phone", contacts.saved("someone-else"))

        answer = { listOf(member("owner", UserRole.Owner, null)) }
        assertNull(contacts.refresh("f1", "me"))
        assertNull(contacts.saved("me"))
    }
}
