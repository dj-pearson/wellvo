package net.dailyok.android.data.models

import androidx.annotation.StringRes
import androidx.compose.runtime.Immutable
import net.dailyok.android.R

/** What on-demand-checkin said about "check on them now". The request exists either way. */
enum class PromptDelivery {
    /** A device got it, or the server is too old to say. */
    Sent,
    PhoneNotReached,

    /** They check in by text, so there is no app or device to reach. */
    TextNotSent;

    companion object {
        fun from(deviceReached: Boolean?, channel: String?): PromptDelivery = when {
            deviceReached != false -> Sent
            channel == "sms" -> TextNotSent
            else -> PhoneNotReached
        }
    }
}

/** A request that got to nobody, and who to call instead. */
@Immutable
data class UnreachedPrompt(val name: String, val phone: String?, val delivery: PromptDelivery) {
    @get:StringRes
    val title: Int
        get() = if (delivery == PromptDelivery.TextNotSent) R.string.prompt_text_not_sent_title
            else R.string.prompt_phone_not_reached_title

    @get:StringRes
    val detail: Int
        get() = if (delivery == PromptDelivery.TextNotSent) R.string.prompt_text_not_sent_detail
            else R.string.prompt_phone_not_reached_detail

    /** Null when there is no number to call. */
    val number: String? get() = phone?.let(UrgentContact::dialable)
}
