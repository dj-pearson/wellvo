package net.dailyok.android.services

import android.content.SharedPreferences
import net.dailyok.android.util.InviteToken
import net.dailyok.android.util.SecureStorage
import javax.inject.Inject
import javax.inject.Singleton

/**
 * The invite someone tapped before they had the app. The invite page passes its
 * token through the Play Store, which keeps answering with it for 90 days, so it
 * is read once per install and kept until it has been used.
 *
 * It is kept across launches because signing in comes first: the app can be closed
 * while the person looks up their verification code.
 */
@Singleton
class InstallInvite @Inject constructor(
    private val reader: InstallReferrerReader,
    /** Not [secureStorage], which signing out empties: that must not bring a used invite back. */
    private val prefs: SharedPreferences,
    private val secureStorage: SecureStorage
) {
    /** The token still to be redeemed, or null. */
    suspend fun pendingToken(): String? {
        if (!prefs.getBoolean(REFERRER_READ, false)) {
            when (val referrer = reader.read()) {
                InstallReferrer.TryLater -> return null
                InstallReferrer.Unsupported -> Unit
                is InstallReferrer.Read -> InviteToken.fromReferrer(referrer.text)?.let { token ->
                    if (!secureStorage.saveSync(PENDING_TOKEN, token)) return token
                }
            }
            prefs.edit().putBoolean(REFERRER_READ, true).apply()
        }
        return secureStorage.load(PENDING_TOKEN)
    }

    /** Redeemed, given up on, or not for whoever signs in next. */
    fun clear() = secureStorage.delete(PENDING_TOKEN)

    private companion object {
        const val REFERRER_READ = "install_referrer_read"
        const val PENDING_TOKEN = "install_invite_token"
    }
}
