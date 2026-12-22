package net.dailyok.android.viewmodels

import androidx.compose.runtime.Immutable
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import net.dailyok.android.data.models.InvitePreview
import net.dailyok.android.network.ApiService
import net.dailyok.android.network.DailyOKError
import javax.inject.Inject

@Immutable
sealed interface AcceptInviteState {
    data object Hidden : AcceptInviteState
    data class EnterCode(val code: String = "", val isLoading: Boolean = false, val error: String? = null) : AcceptInviteState
    /**
     * [quietly] when a link was opened: most often it is one they accepted long ago, and
     * then there is nothing to show.
     */
    data class Checking(val quietly: Boolean) : AcceptInviteState
    data class Ask(val invite: InvitePreview, val isLoading: Boolean = false, val error: String? = null) : AcceptInviteState
    data class Stopped(val message: String, val canRetry: Boolean) : AcceptInviteState
    data class Joined(val invite: InvitePreview) : AcceptInviteState
}

/**
 * An invite for someone who already uses the app: say what it is for, and join only
 * when they accept. People with no family yet have ReceiverOnboarding instead.
 */
@HiltViewModel
class AcceptInviteViewModel @Inject constructor(
    private val apiService: ApiService
) : ViewModel() {

    private sealed interface Source {
        data class Link(val token: String) : Source
        data class Code(val code: String) : Source
    }

    private val _state = MutableStateFlow<AcceptInviteState>(AcceptInviteState.Hidden)
    val state: StateFlow<AcceptInviteState> = _state.asStateFlow()

    private var source: Source? = null
    private var job: Job? = null

    fun openLink(token: String) {
        source = Source.Link(token)
        _state.value = AcceptInviteState.Checking(quietly = true)
        preview()
    }

    fun enterCode() {
        close()
        _state.value = AcceptInviteState.EnterCode()
    }

    fun updateCode(code: String) {
        val current = _state.value as? AcceptInviteState.EnterCode ?: return
        if (current.isLoading || code.length > 6 || !code.all { it in '0'..'9' }) return
        _state.value = AcceptInviteState.EnterCode(code)
    }

    fun submitCode() {
        val current = _state.value as? AcceptInviteState.EnterCode ?: return
        if (current.isLoading || current.code.length != 6) return
        source = Source.Code(current.code)
        _state.value = current.copy(isLoading = true, error = null)
        preview()
    }

    fun retry() {
        if (source == null) return
        _state.value = AcceptInviteState.Checking(quietly = false)
        preview()
    }

    fun accept() {
        val ask = _state.value as? AcceptInviteState.Ask ?: return
        val from = source ?: return
        if (ask.isLoading) return
        _state.value = ask.copy(isLoading = true, error = null)
        job = viewModelScope.launch {
            _state.value = try {
                when (from) {
                    is Source.Link -> apiService.acceptInvite(from.token)
                    is Source.Code -> apiService.redeemCode(from.code)
                }
                AcceptInviteState.Joined(ask.invite)
            } catch (e: DailyOKError) {
                when {
                    // They are in the family: an earlier try got through.
                    e is DailyOKError.Rejected && e.status == 409 -> AcceptInviteState.Joined(ask.invite)
                    e is DailyOKError.Rejected && e.status != 429 -> AcceptInviteState.Stopped(e.message, canRetry = false)
                    else -> ask.copy(isLoading = false, error = message(e))
                }
            }
        }
    }

    /** Not while joining: the answer would then be lost, and they'd be in after all. */
    fun dismiss() {
        if ((_state.value as? AcceptInviteState.Ask)?.isLoading != true) close()
    }

    /** Declined, finished, or signed out. An invite that wasn't accepted stays open. */
    fun close() {
        job?.cancel()
        source = null
        _state.value = AcceptInviteState.Hidden
    }

    private fun preview() {
        val from = source ?: return
        job?.cancel()
        job = viewModelScope.launch {
            _state.value = try {
                val invite = when (from) {
                    is Source.Link -> apiService.previewInvite(token = from.token)
                    is Source.Code -> apiService.previewInvite(code = from.code)
                }
                answer(invite, fromLink = from is Source.Link)
            } catch (e: DailyOKError) {
                failed(e, from)
            }
        }
    }

    private fun failed(e: DailyOKError, from: Source): AcceptInviteState = when {
        from is Source.Code -> AcceptInviteState.EnterCode(from.code, error = message(e))
        e is DailyOKError.Rejected && e.status !in listOf(404, 429) -> AcceptInviteState.Stopped(e.message, canRetry = false)
        else -> AcceptInviteState.Stopped(message(e), canRetry = true)
    }

    companion object {
        /**
         * People tap the link in the old text message just to open the app, so a link to
         * the family they are in says nothing.
         */
        fun answer(invite: InvitePreview, fromLink: Boolean): AcceptInviteState {
            val refusal = invite.refusal
            return when {
                refusal == null && invite.role in listOf("viewer", "receiver") -> AcceptInviteState.Ask(invite)
                refusal == null -> AcceptInviteState.Stopped("Update Daily OK to use this invite.", canRetry = false)
                refusal.reason == "already_member" && fromLink -> AcceptInviteState.Hidden
                else -> AcceptInviteState.Stopped(refusal.error, canRetry = false)
            }
        }

        private fun message(e: DailyOKError): String = when {
            // 404: a server that can't show what an invite is for yet.
            e is DailyOKError.Rejected && e.status != 404 -> e.message
            e is DailyOKError.Offline || e is DailyOKError.Network ->
                "We couldn't reach Daily OK. Check your connection and try again."
            e is DailyOKError.Auth -> e.message
            else -> "We couldn't open this invite right now. Please try again later."
        }
    }
}
