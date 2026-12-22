package net.dailyok.android.data

import net.dailyok.android.data.models.AppUser
import net.dailyok.android.data.models.Family
import net.dailyok.android.data.models.FamilyMember
import net.dailyok.android.data.models.InvitePreview
import net.dailyok.android.data.models.MemberStatus
import net.dailyok.android.data.models.SubscriptionStatus
import net.dailyok.android.data.models.SubscriptionTier
import net.dailyok.android.data.models.UserRole
import net.dailyok.android.data.models.WatchOver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.Instant
import java.time.ZoneId
import java.util.Locale

class WatchOverTest {

    private fun family(id: String, owner: String, mode: String? = "family") = Family(
        id = id, name = "Family $id", ownerId = owner, subscriptionTier = SubscriptionTier.Free,
        subscriptionStatus = SubscriptionStatus.Active, maxReceivers = 1, maxViewers = 1, createdAt = "", mode = mode
    )

    private fun member(family: String, user: String, role: UserRole, phone: String? = "+1500", status: MemberStatus = MemberStatus.Active, name: String = user) =
        FamilyMember(
            id = "$family-$user", familyId = family, userId = user, role = role, status = status,
            user = AppUser(id = user, phone = phone, displayName = name, role = role, timezone = "UTC", createdAt = "", updatedAt = "")
        )

    @Test
    fun `receivers are watched in a family, and the owner where they check in for themselves`() {
        val people = WatchOver.people(
            me = "me",
            families = listOf(family("a", "owner"), family("s", "sol", mode = "solo"), family("old", "x", mode = null)),
            members = listOf(
                member("a", "owner", UserRole.Owner), member("a", "mom", UserRole.Receiver),
                member("a", "gone", UserRole.Receiver, status = MemberStatus.Deactivated),
                member("a", "me", UserRole.Viewer), member("a", "other", UserRole.Viewer),
                member("s", "sol", UserRole.Owner, phone = " "), member("s", "me", UserRole.Viewer),
                member("old", "x", UserRole.Owner), member("old", "dad", UserRole.Receiver, name = "")
            )
        )
        assertEquals(listOf("dad" to "Family old", "mom" to "mom", "sol" to "sol"), people.map { it.userId to it.name })
        assertNull("a blank number can't be called", people.last().phone)
    }

    @Test
    fun `only an alert about someone opens them`() {
        assertEquals("mom", WatchOver.personToShow("URGENT_ALERT", "mom"))
        assertEquals("mom", WatchOver.personToShow("LOCATION_ALERT", "mom"))
        assertNull(WatchOver.personToShow("URGENT_ALERT", null))
        // The user's own check-in.
        assertNull(WatchOver.personToShow("CHECKIN_REQUEST", "me"))
        assertNull(WatchOver.personToShow("CHECKIN_REMINDER", "me"))
    }

    @Test
    fun `a check-in time is given in the phone's own zone`() {
        val zone = ZoneId.of("America/New_York")
        val now = Instant.parse("2026-12-22T14:00:00Z")
        fun at(time: String) = WatchOver.describe(time, now, zone, Locale.UK)
        assertEquals("today at 08:15", at("2026-12-22T13:15:00+00:00"))
        assertEquals("yesterday at 22:15", at("2026-12-22T03:15:00.123+00:00"))
        assertEquals("1 Dec 2026 at 08:15", at("2026-12-01T13:15:00Z"))
        assertNull(at("soon"))
        assertEquals("08:30", InvitePreview("receiver", checkinTime = "08:30:00").checkinTimeText(Locale.UK))
        assertNull(InvitePreview("receiver", checkinTime = "x").checkinTimeText())
    }
}
