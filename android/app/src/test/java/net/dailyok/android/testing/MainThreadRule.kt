package net.dailyok.android.testing

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.rules.TestRule
import org.junit.runner.Description
import org.junit.runners.model.Statement
import kotlin.coroutines.ContinuationInterceptor

/**
 * Makes the test's thread Main, as on a phone: view models only ever change their
 * state from there. With Dispatchers.Unconfined they change it from whichever network
 * thread answered, and two changes at once can lose one.
 *
 * A runBlocking inside the test lets waiting work run.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class MainThreadRule : TestRule {
    private val viewModels = mutableListOf<ViewModel>()

    /** Stop [viewModel] when the test ends: resetMain() fails if Main is in use. */
    fun <T : ViewModel> own(viewModel: T): T = viewModel.also { viewModels += it }

    override fun apply(base: Statement, description: Description) = object : Statement() {
        override fun evaluate() = runBlocking {
            Dispatchers.setMain(coroutineContext[ContinuationInterceptor] as CoroutineDispatcher)
            try {
                base.evaluate()
            } finally {
                viewModels.forEach { it.viewModelScope.coroutineContext[Job]?.cancelAndJoin() }
                Dispatchers.resetMain()
            }
        }
    }
}
