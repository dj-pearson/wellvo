package net.dailyok.android.data.models

import androidx.annotation.StringRes
import androidx.compose.runtime.Immutable
import kotlinx.serialization.Serializable
import net.dailyok.android.R
import net.dailyok.android.network.DailyOKError

/** What a receiver can ask for. Mirrors UrgentRequest.swift. */
enum class UrgentKind(val responseType: String) {
    NeedHelp("need_help"),
    CallMe("call_me")
}

/** Why an urgent request is not shown as sent. */
enum class UrgentFailure(@StringRes val message: Int) {
    /**
     * No connection, so the request never left this phone. Nothing is queued: a
     * request for help that arrives hours later is not help.
     */
    Offline(R.string.urgent_offline),
    /** The server took the request but had no way to reach anyone. */
    NobodyReached(R.string.urgent_nobody_reached),
    /**
     * It may have arrived, but nothing said that anyone was told: it timed out,
     * or the server is too old to report it.
     */
    Unconfirmed(R.string.urgent_unconfirmed),
    /** The server refused or failed the request. */
    Failed(R.string.urgent_failed);

    companion object {
        fun from(error: Throwable, wasOnline: Boolean): UrgentFailure = when {
            !wasOnline || error is DailyOKError.Offline -> Offline
            error is DailyOKError.Network -> Unconfirmed
            else -> Failed
        }
    }
}

/** Where the current urgent request stands. Only [Sent] may be shown as success. */
@Immutable
sealed interface UrgentState {
    data object Idle : UrgentState
    data class Sending(val kind: UrgentKind) : UrgentState
    data class Sent(val kind: UrgentKind) : UrgentState
    data class NotSent(val kind: UrgentKind, val failure: UrgentFailure) : UrgentState

    @get:StringRes
    val title: Int?
        get() = when (this) {
            Idle -> null
            is Sending -> R.string.urgent_sending
            is Sent -> R.string.urgent_sent
            is NotSent ->
                if (failure == UrgentFailure.Unconfirmed) R.string.urgent_not_confirmed else R.string.urgent_not_sent
        }

    @get:StringRes
    val detail: Int?
        get() = when (this) {
            Idle, is Sending -> null
            is Sent ->
                if (kind == UrgentKind.CallMe) R.string.urgent_sent_call_me else R.string.urgent_sent_need_help
            is NotSent -> failure.message
        }

    companion object {
        /** The server's answer: nobody told, or nothing said about it, is not "sent". */
        fun from(kind: UrgentKind, alerted: Boolean?): UrgentState = when (alerted) {
            true -> Sent(kind)
            false -> NotSent(kind, UrgentFailure.NobodyReached)
            null -> NotSent(kind, UrgentFailure.Unconfirmed)
        }
    }
}

/** What process-checkin-response said about an urgent request. */
data class UrgentSendResult(
    /** Whether anyone in the family was told. Null when the server predates the field. */
    val alerted: Boolean?,
    val checkIn: CheckIn?
)

/** The person the receiver can phone when a request does not get through. */
@Immutable
@Serializable
data class UrgentContact(val name: String, val phone: String) {

    companion object {
        /** What to dial, or null when [phone] has no digits. */
        fun dialable(phone: String): String? =
            phone.filter { it == '+' || it in '0'..'9' }.takeIf { number -> number.any { it != '+' } }

        /** The owner if they have a phone number, otherwise the first viewer who does. */
        fun choose(members: List<FamilyMember>, receiverId: String): UrgentContact? {
            val others = members.filter { it.userId != receiverId && it.status == MemberStatus.Active }
            return (others.filter { it.role == UserRole.Owner } + others.filter { it.role == UserRole.Viewer })
                .firstNotNullOfOrNull { member ->
                    val user = member.user ?: return@firstNotNullOfOrNull null
                    user.phone?.takeIf { dialable(it) != null }?.let { UrgentContact(user.displayName, it) }
                }
        }
    }
}
