package net.dailyok.android.util

/** The token in an invite link. Whoever holds one can join that family: never log it. */
object InviteToken {
    /** The key in a Play install link's `referrer` parameter. */
    const val REFERRER_KEY = "invite_token"

    // The server makes 64 hex digits. The bounds match website/src/lib/invite.ts.
    private val referrerToken = Regex("[0-9a-fA-F]{16,128}")
    private val hex = Regex("[0-9a-fA-F]+")

    /** Whether a token from an invite link looks like one. The server has the last word. */
    fun isValid(token: String): Boolean = token.length <= 500 && hex.matches(token)

    /**
     * The token in an install referrer such as `invite_token=<token>&utm_source=invite`,
     * or null when there is none, it is malformed, or there are two different ones.
     * Play normally hands the referrer over decoded; the encoded form is read too.
     */
    fun fromReferrer(referrer: String?): String? {
        if (referrer.isNullOrBlank()) return null
        val query = if ('=' in referrer) referrer else {
            referrer.replace("%3D", "=", ignoreCase = true).replace("%26", "&")
        }
        return query.split('&')
            .filter { it.startsWith("$REFERRER_KEY=") }
            .map { it.substringAfter('=') }
            .distinct()
            .singleOrNull()
            ?.takeIf { referrerToken.matches(it) }
    }
}
