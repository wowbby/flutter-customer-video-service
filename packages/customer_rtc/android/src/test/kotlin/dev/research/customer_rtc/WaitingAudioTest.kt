package dev.research.customer_rtc

import org.junit.Assert.*
import org.junit.Test

class WaitingAudioTest {
    private val waiting = mapOf("sessionId" to "current", "waitingAudio" to true,
        "phase" to "waiting", "businessState" to "requested")
    private val answer = waiting + mapOf("phase" to "joining", "businessState" to "accepted")
    private val connected = (answer - "waitingAudio") + mapOf("backgroundAudio" to true, "phase" to "connected")

    @Test fun reserveRequiresAuthorizedVisibleForegroundWait() {
        fun reserve(snapshot: Map<*, *>, foreground: Boolean = true, granted: Boolean = true) =
            BackgroundCall.canReserve("current", snapshot, foreground, granted)
        assertTrue(reserve(waiting))
        assertTrue(reserve(waiting + ("businessState" to "ringing")))
        assertFalse(reserve(waiting, foreground = false))
        assertFalse(reserve(waiting, granted = false))
        assertFalse(reserve(waiting - "waitingAudio"))
        assertFalse(reserve(waiting + ("admissionPending" to true)))
        assertFalse(reserve(waiting + ("probe" to true)))
        assertFalse(reserve(waiting + ("sessionId" to "stale")))
        assertFalse(reserve(waiting + ("phase" to "ending")))
        assertFalse(reserve(answer))
    }

    @Test fun backgroundWaitNeedsNoEngineAndOnlyAnswerCanEnableFirstJoin() {
        val call = BackgroundCall("current", admittedWait = true)
        fun admit(snapshot: Map<*, *>, requested: Boolean = true, running: Boolean = true,
                  granted: Boolean = true) = call.canAnswer(snapshot, requested, true, running, granted)
        assertTrue(call.eligible(waiting))
        assertTrue(call.pause(hasEngine = false) { error("No engine exists during waiting") })
        assertFalse(call.retain(serviceActive = false))
        assertFalse(admit(answer))
        assertTrue(call.retain(serviceActive = true))
        assertFalse(call.retain(serviceActive = true))
        assertFalse(admit(waiting))
        assertFalse(admit(answer + ("businessState" to "ringing")))
        assertFalse(admit(answer + ("phase" to "ending")))
        assertFalse(admit(answer + ("sessionId" to "stale")))
        assertFalse(admit(answer - "waitingAudio"))
        assertFalse(admit(answer, requested = false))
        assertFalse(admit(answer, granted = false))
        assertFalse(admit(answer, running = false))
        assertTrue(admit(answer))
        assertTrue(call.eligible(connected))
        assertFalse(admit(connected + ("phase" to "joining")))
        call.joined = true
        assertFalse(admit(answer))
        assertTrue(call.eligible(connected))
        assertTrue(call.audioOnly)
        assertFalse(BackgroundCall("current").canAnswer(answer, true, true, true, true))
    }

    @Test fun cameraBootstrapWaitsForBothForegroundAndJoinedInEitherOrder() {
        for (joinFirst in listOf(true, false)) {
            val call = BackgroundCall("current", admittedWait = true)
            call.pause(hasEngine = false) { error("Camera started while waiting") }
            call.retain(true)
            call.deferVideo()
            assertFalse(call.activateVideo { error("Hidden camera") })
            if (joinFirst) call.joined = true else call.foreground()
            assertFalse(call.activateVideo { error("Missing gate") })
            if (joinFirst) call.foreground() else call.joined = true
            assertTrue(call.activateVideo { 0 })
            assertTrue(call.activateVideo { error("Already activated") })
            assertTrue(call.restore { error("Camera already running") })
            assertTrue(call.pause { assertFalse(it); 0 })
            assertTrue(call.retain(true))
            call.foreground()
            assertTrue(call.restore { assertTrue(it); 0 })
        }
    }

    @Test fun togglingCameraOffDuringDeferredJoinPreventsAutomaticCapture() {
        val call = BackgroundCall("current", admittedWait = true)
        call.deferVideo()
        call.setCamera(false) { error("No video module yet") }
        call.joined = true
        assertFalse(call.activateVideo { error("User chose camera off") })
        call.setCamera(true) { error("Defer to the foreground video bootstrap") }
        assertFalse(call.activateVideo { -7 })
        assertTrue(call.videoDeferred)
        assertTrue(call.activateVideo { 0 })
    }

    @Test fun foregroundWaitReturnAndRapidHomeDoNotReviveAnOldGrant() {
        val call = BackgroundCall("current", admittedWait = true)
        repeat(2) {
            assertTrue(call.pause(hasEngine = false) { error("Wait cannot start video") })
            assertTrue(call.retain(true))
            call.foreground()
            assertFalse(call.audioOnly)
            assertTrue(call.restore { error("No preview exists") })
            assertFalse(call.retain(true))
        }
        assertTrue(call.canAnswer(answer, true, false, false, true))
        assertFalse(call.canAnswer(answer, true, true, true, true))
        assertFalse(call.eligible(answer + ("phase" to "ending")))
        assertFalse(call.eligible(answer + ("sessionId" to "next")))
    }
}
