package net.dailyok.android.services

import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClient.BillingResponseCode
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import io.mockk.every
import io.mockk.mockk
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The outcome of a Play purchase has to reach the paywall, not the Play callback. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SubscriptionPurchaseTest {

    private val service = SubscriptionService(mockk(relaxed = true))

    private fun result(code: Int) = BillingResult.newBuilder().setResponseCode(code).build()

    private fun connect(launchCode: Int) {
        val client = mockk<BillingClient>(relaxed = true) {
            every { isReady } returns true
            every { launchBillingFlow(any(), any()) } returns result(launchCode)
        }
        SubscriptionService::class.java.getDeclaredField("billingClient").apply {
            isAccessible = true
            set(service, client)
        }
    }

    private val product = mockk<ProductDetails>(relaxed = true) {
        every { oneTimePurchaseOfferDetails } returns null
    }

    private suspend fun purchase() = runCatching { service.purchase(mockk(relaxed = true), product, "offer") }

    @Test
    fun `cancelling in Play fails the purchase as cancelled`() = runTest(UnconfinedTestDispatcher()) {
        connect(BillingResponseCode.OK)
        val outcome = async(start = CoroutineStart.UNDISPATCHED) { purchase() }

        service.onPurchasesUpdated(result(BillingResponseCode.USER_CANCELED), null)

        val error = outcome.await().exceptionOrNull()
        assertTrue("got $error", error is BillingError.UserCancelled)
    }

    @Test
    fun `a billing flow that cannot start fails the purchase`() = runTest(UnconfinedTestDispatcher()) {
        connect(BillingResponseCode.BILLING_UNAVAILABLE)

        val error = purchase().exceptionOrNull()

        assertTrue("got $error", error is BillingError.Unknown)
    }

    @Test
    fun `a completed purchase is returned`() = runTest(UnconfinedTestDispatcher()) {
        connect(BillingResponseCode.OK)
        val bought = mockk<Purchase>(relaxed = true)
        val outcome = async(start = CoroutineStart.UNDISPATCHED) { purchase() }

        service.onPurchasesUpdated(result(BillingResponseCode.OK), mutableListOf(bought))

        assertSame(bought, outcome.await().getOrThrow())
    }

    @Test
    fun `OK with no purchases ends the purchase instead of hanging`() {
        for (purchases in listOf(null, mutableListOf<Purchase>())) runTest(UnconfinedTestDispatcher()) {
            connect(BillingResponseCode.OK)
            val outcome = async(start = CoroutineStart.UNDISPATCHED) { purchase() }

            service.onPurchasesUpdated(result(BillingResponseCode.OK), purchases)

            val error = outcome.await().exceptionOrNull()
            assertTrue("got $error", error is BillingError.NothingPurchased)
        }
    }
}
