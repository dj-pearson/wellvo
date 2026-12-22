package net.dailyok.android.services

import android.content.Context
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerClient.InstallReferrerResponse
import com.android.installreferrer.api.InstallReferrerStateListener
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import javax.inject.Inject
import javax.inject.Singleton

sealed interface InstallReferrer {
    /** Not a data class: its toString() would print the text, which can hold an invite token. */
    class Read(val text: String?) : InstallReferrer

    /** This phone will never say, for example because it has no Play Store. */
    data object Unsupported : InstallReferrer

    /** Play did not answer this time. */
    data object TryLater : InstallReferrer
}

/** Asks the Play Store which link this app was installed from. */
@Singleton
class InstallReferrerReader(private val newClient: () -> InstallReferrerClient) {

    @Inject
    constructor(@ApplicationContext context: Context) : this({ InstallReferrerClient.newBuilder(context).build() })

    suspend fun read(): InstallReferrer {
        val client = try {
            newClient()
        } catch (_: Exception) {
            return InstallReferrer.TryLater
        }
        val answer = CompletableDeferred<InstallReferrer>()
        try {
            client.startConnection(object : InstallReferrerStateListener {
                override fun onInstallReferrerSetupFinished(responseCode: Int) {
                    answer.complete(
                        when (responseCode) {
                            InstallReferrerResponse.OK -> try {
                                InstallReferrer.Read(client.installReferrer.installReferrer)
                            } catch (_: Exception) {
                                InstallReferrer.TryLater
                            }
                            InstallReferrerResponse.FEATURE_NOT_SUPPORTED,
                            InstallReferrerResponse.DEVELOPER_ERROR -> InstallReferrer.Unsupported
                            else -> InstallReferrer.TryLater
                        }
                    )
                }

                override fun onInstallReferrerServiceDisconnected() {
                    answer.complete(InstallReferrer.TryLater)
                }
            })
            return withTimeoutOrNull(TIMEOUT_MS) { answer.await() } ?: InstallReferrer.TryLater
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            // Binding to the Play Store can be refused.
            return InstallReferrer.TryLater
        } finally {
            try {
                client.endConnection()
            } catch (_: Exception) {
            }
        }
    }

    private companion object {
        const val TIMEOUT_MS = 10_000L
    }
}
