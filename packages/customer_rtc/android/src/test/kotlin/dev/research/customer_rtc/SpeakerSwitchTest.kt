package dev.research.customer_rtc

import org.junit.Assert.*
import org.junit.Test

class SpeakerSwitchTest {
    private var active = true
    private var actual: Boolean? = false
    private var code = 0
    private val attempts = mutableListOf<Boolean>()
    private val results = mutableListOf<Int>()
    private val queued = mutableListOf<Runnable>()
    private fun request() = SpeakerSwitch(true, { active }, { actual }, {
        attempts.add(it)
        code
    }, { queued.add(it) }, { results.add(it) })

    @Test fun sdkAcceptanceAloneDoesNotConfirmAndMismatchedRouteHasBoundedRetries() {
        val change = request()
        change.start()
        assertTrue(results.isEmpty())
        change.observed("earpiece")
        repeat(3) { queued.removeAt(0).run() }
        assertEquals(3, attempts.size)
        assertTrue(queued.isEmpty())
        assertTrue(results.single() != 0)
    }

    @Test fun transientFailureThenRouteCallbackCompletesExactlyOnce() {
        code = -3
        val change = request()
        change.start()
        code = 0
        queued.removeAt(0).run()
        change.observed("speaker")
        queued.removeAt(0).run()
        assertEquals(listOf(0), results)
        assertEquals(2, attempts.size)
    }

    @Test fun actualRouteReadbackCanConfirmWithoutCallback() {
        request().start()
        actual = true
        queued.removeAt(0).run()
        assertEquals(listOf(0), results)
        assertEquals(1, attempts.size)
    }

    @Test fun automaticRestoreNeverSendsACommandWhenExternalOrAlreadyCorrect() {
        actual = null
        request().run()
        actual = true
        request().run()
        assertTrue(attempts.isEmpty())
        assertTrue(results.first() != 0)
        assertEquals(0, results.last())
        assertTrue(queued.isEmpty())
    }

    @Test fun cancellationIgnoresLateCallbackAndQueuedWork() {
        val change = request()
        change.start()
        change.cancel()
        change.observed("speaker")
        queued.removeAt(0).run()
        assertEquals(1, attempts.size)
        assertTrue(results.single() != 0)
    }

    @Test fun externalRouteOrStaleTicketStopsRetry() {
        val change = request()
        change.start()
        change.observed("bluetooth")
        queued.removeAt(0).run()
        request().start()
        active = false
        queued.removeAt(0).run()
        assertEquals(2, attempts.size)
        assertEquals(2, results.size)
        assertTrue(results.all { it != 0 })
    }
}
