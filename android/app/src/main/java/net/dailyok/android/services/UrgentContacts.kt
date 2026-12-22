package net.dailyok.android.services

import kotlinx.coroutines.CancellationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import net.dailyok.android.data.models.UrgentContact
import net.dailyok.android.util.SecureStorage
import javax.inject.Inject
import javax.inject.Singleton

/**
 * Who a receiver can phone when a request does not get through. Saved on the phone
 * so "Call" works with no data connection; encrypted because it is someone else's
 * number, per user, and forgotten on sign-out (SecureStorage.clear).
 */
@Singleton
class UrgentContacts @Inject constructor(
    private val familyService: FamilyService,
    private val secureStorage: SecureStorage
) {
    fun saved(receiverId: String): UrgentContact? = secureStorage.load(key(receiverId))?.let {
        runCatching { Json.decodeFromString<UrgentContact>(it) }.getOrNull()
    }

    /** Look the number up again. A failed lookup keeps the saved one. */
    suspend fun refresh(familyId: String, receiverId: String): UrgentContact? {
        val members = try {
            familyService.getFamilyMembers(familyId)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return saved(receiverId)
        }
        val contact = UrgentContact.choose(members, receiverId)
        if (contact != null) secureStorage.save(key(receiverId), Json.encodeToString(contact))
        else secureStorage.delete(key(receiverId))
        return contact
    }

    private fun key(receiverId: String) = "urgent_contact_$receiverId"
}
