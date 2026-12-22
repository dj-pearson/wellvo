package net.dailyok.android.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.net.URLDecoder
import java.net.URLEncoder

class InviteTokenTest {

    private val token = "0123456789abcdef".repeat(4)

    @Test
    fun `the token is read from the referrer the invite page sends`() {
        assertEquals(token, InviteToken.fromReferrer("invite_token=$token"))
        assertEquals(token, InviteToken.fromReferrer("invite_token=$token&utm_source=invite"))
        assertEquals(token, InviteToken.fromReferrer("utm_source=invite&utm_medium=&invite_token=$token"))
        assertEquals(token.uppercase(), InviteToken.fromReferrer("invite_token=${token.uppercase()}"))
    }

    @Test
    fun `a percent-encoded link parameter survives the round trip`() {
        val parameter = URLEncoder.encode("invite_token=$token&utm_source=invite", "UTF-8")

        assertEquals(token, InviteToken.fromReferrer(URLDecoder.decode(parameter, "UTF-8")))
        assertEquals("handed over still encoded", token, InviteToken.fromReferrer(parameter))
        assertEquals(token, InviteToken.fromReferrer("invite_token%3d$token"))
    }

    @Test
    fun `the same token twice is one token`() {
        assertEquals(token, InviteToken.fromReferrer("invite_token=$token&invite_token=$token"))
    }

    @Test
    fun `referrers without an invite give nothing`() {
        listOf(
            null, "", "   ", "&", "=", "&&==&", "utm_source=google-play&utm_medium=organic", "(not set)",
            "gclid=abc", token, "token=$token", "my_invite_token=$token", "INVITE_TOKEN=$token", "invite_token"
        ).forEach { assertNull("from <$it>", InviteToken.fromReferrer(it)) }
    }

    @Test
    fun `malformed tokens give nothing`() {
        listOf(
            "", " ", "abc", "a".repeat(15), "a".repeat(129), "a".repeat(100_000),
            "g".repeat(64), "$token ", " $token", "$token\n", "$token\u0000", "$token=", "$token#x", "$token/../x",
            "$token%26x%3Dy", "%", "%zz", "%E0%A4%A", "\u0660".repeat(64), "\uFF11".repeat(64),
            "<script>alert(1)</script>", "' OR 1=1 --", "https://dailyok.net/invite/$token"
        ).forEach { assertNull("from <${it.take(80)}>", InviteToken.fromReferrer("invite_token=$it")) }
    }

    @Test
    fun `two different tokens are not guessed between`() {
        assertNull(InviteToken.fromReferrer("invite_token=$token&invite_token=${token.reversed()}"))
    }
}
