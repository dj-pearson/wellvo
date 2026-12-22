package net.dailyok.android.data.models

import androidx.compose.runtime.Immutable
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.time.Instant
import java.time.LocalTime
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** Someone whose missed check-ins alert this user, who is a viewer in their family. */
@Immutable
data class WatchedPerson(
    val userId: String,
    val familyId: String,
    val name: String,
    val familyName: String,
    val phone: String?
)

object WatchOver {
    /**
     * Everyone who checks in to [families], where [me] is a viewer: the receivers, or the
     * owner in a family of someone who checks in for themselves.
     */
    fun people(me: String, families: List<Family>, members: List<FamilyMember>): List<WatchedPerson> =
        families.flatMap { family ->
            val active = members.filter { it.familyId == family.id && it.status == MemberStatus.Active && it.userId != me }
            val watched = if (family.mode == Family.MODE_SOLO) active.filter { it.userId == family.ownerId }
            else active.filter { it.role == UserRole.Receiver }
            watched.map {
                WatchedPerson(
                    userId = it.userId,
                    familyId = family.id,
                    name = it.user?.displayName?.takeIf(String::isNotBlank) ?: family.name,
                    familyName = family.name,
                    phone = it.user?.phone?.takeIf(String::isNotBlank)
                )
            }
        }.distinctBy { it.userId to it.familyId }.sortedBy { it.name.lowercase() }

    /** The person a tapped notification is about, or null when it is about this user's own check-in. */
    fun personToShow(notificationType: String, receiverId: String?): String? =
        receiverId.takeIf { notificationType == "URGENT_ALERT" || notificationType == "LOCATION_ALERT" }

    /** When a check-in was made, in [zone]: "today at 9:15 AM". Null when it can't be read. */
    fun describe(checkedInAt: String, now: Instant, zone: ZoneId, locale: Locale = Locale.getDefault()): String? {
        val at = runCatching { OffsetDateTime.parse(checkedInAt).atZoneSameInstant(zone) }.getOrNull() ?: return null
        val time = at.format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale))
        val today = now.atZone(zone).toLocalDate()
        return when (at.toLocalDate()) {
            today -> "today at $time"
            today.minusDays(1) -> "yesterday at $time"
            else -> at.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale)) + " at $time"
        }
    }
}

/** What an invite is for, from /preview-invite. */
@Serializable
data class InvitePreview(
    val role: String,
    @SerialName("owner_name")
    val ownerName: String? = null,
    @SerialName("checkin_time")
    val checkinTime: String? = null,
    val refusal: InviteRefusal? = null
) {
    val isViewer: Boolean get() = role == "viewer"

    /** "8:00 AM" from the server's "08:00:00", or null. */
    fun checkinTimeText(locale: Locale = Locale.getDefault()): String? = checkinTime?.let {
        runCatching {
            LocalTime.parse(it).format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale))
        }.getOrNull()
    }
}

/** Why the invite can't be accepted. [error] is written for the person reading it. */
@Serializable
data class InviteRefusal(val error: String, val reason: String)
