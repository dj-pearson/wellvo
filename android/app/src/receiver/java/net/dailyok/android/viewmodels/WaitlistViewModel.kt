package net.dailyok.android.viewmodels

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import io.github.jan.supabase.SupabaseClient
import io.github.jan.supabase.auth.auth
import io.github.jan.supabase.postgrest.exception.PostgrestRestException
import io.github.jan.supabase.postgrest.postgrest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import net.dailyok.android.network.ApiService
import javax.inject.Inject

enum class WaitlistState { NotJoined, Joining, Joined, Failed }

/** Records that a signed-in person wants to start a family on Android (migration 00061). */
@HiltViewModel
class WaitlistViewModel @Inject constructor(
    private val supabase: SupabaseClient,
    private val apiService: ApiService
) : ViewModel() {

    private val _state = MutableStateFlow(WaitlistState.NotJoined)
    val state: StateFlow<WaitlistState> = _state.asStateFlow()

    fun join() {
        if (_state.value == WaitlistState.Joining || _state.value == WaitlistState.Joined) return
        _state.value = WaitlistState.Joining
        viewModelScope.launch {
            _state.value = try {
                apiService.ensureSession()
                val userId = supabase.auth.currentUserOrNull()?.id
                if (userId == null) {
                    WaitlistState.Failed
                } else {
                    // Insert only: clients can't read the table, so nothing is selected back.
                    supabase.postgrest.from("android_owner_waitlist")
                        .insert(buildJsonObject { put("user_id", userId) })
                    WaitlistState.Joined
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: PostgrestRestException) {
                // One row per person: they joined before.
                if (e.code == UNIQUE_VIOLATION) WaitlistState.Joined else WaitlistState.Failed
            } catch (_: Exception) {
                WaitlistState.Failed
            }
        }
    }

    private companion object {
        const val UNIQUE_VIOLATION = "23505"
    }
}
