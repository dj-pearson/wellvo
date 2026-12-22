package net.dailyok.android.viewmodels

import androidx.compose.runtime.Immutable
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import net.dailyok.android.data.models.WatchedPerson
import net.dailyok.android.services.WatchOverService
import javax.inject.Inject

/** What is known about someone's latest check-in. */
sealed interface LastCheckIn {
    data object Never : LastCheckIn
    data class At(val time: String) : LastCheckIn
}

@Immutable
data class WatchOverState(
    val isOpen: Boolean = false,
    val isLoading: Boolean = false,
    /** Null until it has loaded. */
    val people: List<WatchedPerson>? = null,
    /** By person and family. Missing while loading and when it could not be read. */
    val lastCheckIns: Map<Pair<String, String>, LastCheckIn> = emptyMap(),
    val failed: Boolean = false,
    /** The person a tapped alert is about. */
    val alertAbout: String? = null
) {
    /** The person the alert is about first. */
    val ordered: List<WatchedPerson> get() = people.orEmpty().sortedByDescending { it.userId == alertAbout }
}

@HiltViewModel
class WatchOverViewModel @Inject constructor(
    private val service: WatchOverService
) : ViewModel() {

    private val _state = MutableStateFlow(WatchOverState())
    val state: StateFlow<WatchOverState> = _state.asStateFlow()
    private var job: Job? = null

    fun open() {
        _state.value = WatchOverState(isOpen = true)
        load()
    }

    fun retry() = load()

    /**
     * An alert was tapped. Opens on that person when this user watches over them. An
     * alert about someone in their own family leaves the home screen, which shows them.
     * When that can't be told, [openIfUnknown] says whether to open anyway, with a retry.
     */
    fun openAlert(personId: String, openIfUnknown: Boolean) {
        job?.cancel()
        _state.value = WatchOverState(alertAbout = personId)
        job = viewModelScope.launch {
            val people = fetch()
            when {
                people == null -> _state.update { it.copy(isOpen = openIfUnknown, failed = true) }
                people.any { it.userId == personId } -> {
                    _state.update { it.copy(isOpen = true, people = people) }
                    loadLastCheckIns(people)
                }
                else -> _state.value = WatchOverState()
            }
        }
    }

    /** Closed, or signed out. */
    fun close() {
        job?.cancel()
        _state.value = WatchOverState()
    }

    private fun load() {
        job?.cancel()
        _state.update { it.copy(isLoading = true, failed = false) }
        job = viewModelScope.launch {
            val people = fetch()
            _state.update { it.copy(isLoading = false, people = people, failed = people == null) }
            loadLastCheckIns(people.orEmpty())
        }
    }

    private suspend fun fetch(): List<WatchedPerson>? = try {
        service.people()
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        null
    }

    private suspend fun loadLastCheckIns(people: List<WatchedPerson>) {
        for (person in people) {
            val last = try {
                service.lastCheckIn(person)?.let(LastCheckIn::At) ?: LastCheckIn.Never
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                continue
            }
            _state.update { it.copy(lastCheckIns = it.lastCheckIns + ((person.userId to person.familyId) to last)) }
        }
    }
}
