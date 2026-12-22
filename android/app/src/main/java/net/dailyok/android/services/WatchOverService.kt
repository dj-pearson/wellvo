package net.dailyok.android.services

import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.postgrest.postgrest
import io.github.jan.supabase.postgrest.query.Columns
import io.github.jan.supabase.postgrest.query.Order
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import net.dailyok.android.data.models.Family
import net.dailyok.android.data.models.FamilyMember
import net.dailyok.android.data.models.WatchOver
import net.dailyok.android.data.models.WatchedPerson
import net.dailyok.android.network.ApiService
import net.dailyok.android.network.DailyOKError
import javax.inject.Inject
import javax.inject.Singleton

/** The people this user gets alerts about, in every family where they are a viewer. */
@Singleton
class WatchOverService @Inject constructor(
    private val supabase: SupabaseClient,
    private val apiService: ApiService,
    private val authService: AuthService
) {
    @Serializable
    private data class FamilyId(@SerialName("family_id") val familyId: String)

    @Serializable
    private data class CheckedInAt(@SerialName("checked_in_at") val checkedInAt: String)

    suspend fun people(): List<WatchedPerson> {
        // An alert can open the app before the stored session is back in memory.
        apiService.ensureSession()
        // Not an empty list: that would say there is nobody to watch over.
        val me = authService.currentUserId() ?: throw DailyOKError.Auth()
        val ids = supabase.postgrest.from("family_members")
            .select(Columns.list("family_id")) {
                filter {
                    eq("user_id", me)
                    eq("role", "viewer")
                    eq("status", "active")
                }
            }
            .decodeList<FamilyId>()
            .map { it.familyId }
        if (ids.isEmpty()) return emptyList()

        val families = supabase.postgrest.from("families")
            .select { filter { isIn("id", ids) } }
            .decodeList<Family>()
        val members = supabase.postgrest.from("family_members")
            .select(Columns.raw("*, users(*)")) {
                filter {
                    isIn("family_id", ids)
                    eq("status", "active")
                }
            }
            .decodeList<FamilyMember>()
        return WatchOver.people(me, families, members)
    }

    /** When this person last checked in, or null when they never have. */
    suspend fun lastCheckIn(person: WatchedPerson): String? =
        supabase.postgrest.from("checkins")
            .select(Columns.list("checked_in_at")) {
                filter {
                    eq("receiver_id", person.userId)
                    eq("family_id", person.familyId)
                }
                order("checked_in_at", Order.DESCENDING)
                limit(1)
            }
            .decodeList<CheckedInAt>()
            .firstOrNull()
            ?.checkedInAt
}
