package net.dailyok.android.viewmodels

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import net.dailyok.android.services.AlertEmailService
import javax.inject.Inject

sealed interface AlertEmailState {
    /** Not known yet. Nothing is shown, so a switch can't appear and vanish. */
    data object Checking : AlertEmailState

    /** The server has no such setting: no switch. */
    data object Unavailable : AlertEmailState

    /** The setting couldn't be read. Never shown as "off". */
    data object Failed : AlertEmailState

    data class Ready(
        val isOn: Boolean,
        /** Null when the account has no confirmed address. */
        val address: String?,
        val isSaving: Boolean = false,
        val saveFailed: Boolean = false
    ) : AlertEmailState {
        /** Someone without an address can still turn it off. */
        val canChange: Boolean get() = !isSaving && (isOn || address != null)
    }
}

@HiltViewModel
class AlertEmailViewModel @Inject constructor(private val service: AlertEmailService) : ViewModel() {

    private val _state = MutableStateFlow<AlertEmailState>(AlertEmailState.Checking)
    val state: StateFlow<AlertEmailState> = _state.asStateFlow()

    private var saveCount = 0

    fun load() {
        // It could read the choice from before the save, and put the switch back.
        if ((_state.value as? AlertEmailState.Ready)?.isSaving == true) return
        viewModelScope.launch {
            val savesBefore = saveCount
            try {
                val settings = service.load()
                // Read before a change made in the meantime.
                if (savesBefore != saveCount) return@launch
                _state.value = settings
                    ?.let {
                        AlertEmailState.Ready(
                            isOn = it.isOn,
                            address = it.address,
                            // Not once the server turns out to have the change after all.
                            saveFailed = (_state.value as? AlertEmailState.Ready)
                                ?.let { shown -> shown.saveFailed && shown.isOn == it.isOn } == true
                        )
                    }
                    ?: AlertEmailState.Unavailable
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // A switch already on screen stays: it was read before.
                if (_state.value !is AlertEmailState.Ready) _state.value = AlertEmailState.Failed
            }
        }
    }

    /** The switch moves at once and goes back if the server doesn't take it. */
    fun setOn(isOn: Boolean) {
        val before = _state.value as? AlertEmailState.Ready ?: return
        if (!before.canChange || before.isOn == isOn) return
        saveCount++
        _state.value = before.copy(isOn = isOn, isSaving = true, saveFailed = false)
        viewModelScope.launch {
            _state.value = try {
                service.save(isOn)
                before.copy(isOn = isOn, saveFailed = false)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                before.copy(saveFailed = true)
            }
        }
    }
}
