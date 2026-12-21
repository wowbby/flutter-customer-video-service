package dev.research.customer_rtc

import org.junit.Assert.*
import org.junit.Test

class BackgroundCallTest {
    private val snapshot = mapOf("sessionId" to "call", "backgroundAudio" to true, "phase" to "connected")

    @Test fun requiresSameJoinedCallAndExplicitBusinessOptIn() {
        val call = BackgroundCall("call")
        assertFalse(call.eligible(snapshot))
        call.joined = true
        assertTrue(call.eligible(snapshot))
        assertTrue(call.eligible(snapshot + ("phase" to "reconnecting")))
        assertFalse(call.eligible(snapshot - "backgroundAudio"))
        assertFalse(call.eligible(snapshot + ("backgroundAudio" to false)))
        assertFalse(call.eligible(snapshot + ("sessionId" to "other")))
        assertFalse(call.eligible(snapshot + ("phase" to "ending")))
        assertFalse(call.eligible(snapshot + ("admissionPending" to true)))
        assertFalse(call.eligible(snapshot + ("probe" to true)))
    }

    @Test fun retainsOnlyAfterCameraPausedAndServiceConfirmed() {
        val call = BackgroundCall("call")
        val operations = mutableListOf<Boolean>()
        val camera = { value: Boolean -> operations.add(value); 0 }
        assertFalse(call.retain(serviceActive = true))
        repeat(2) {
            assertTrue(call.pause(camera))
            assertTrue(call.pause(camera))
            assertFalse(call.retain(serviceActive = false))
            assertFalse(call.audioOnly)
            assertTrue(call.retain(serviceActive = true))
            assertFalse(call.retain(serviceActive = true))
            assertTrue(call.audioOnly)
            assertTrue(call.restore(camera)) // A rebind while hidden cannot open the camera.
            call.foreground()
            assertFalse(call.audioOnly)
            assertTrue(call.restore(camera))
            assertTrue(call.restore(camera))
        }
        assertEquals(listOf(false, true, false, true), operations)
    }

    @Test fun cameraOffStaysOffAcrossRapidReturnAndSubsequentCallIsIndependent() {
        val call = BackgroundCall("call")
        assertEquals(0, call.setCamera(false) { assertFalse(it); 0 })
        assertTrue(call.pause { error("Already off") })
        call.foreground() // Returned before service promotion.
        assertTrue(call.restore { error("User turned camera off") })
        assertFalse(call.retain(serviceActive = true))
        val next = BackgroundCall("other")
        assertTrue(next.pause { assertFalse(it); 0 })
        next.foreground()
        assertTrue(next.restore { assertTrue(it); 0 })
    }

    @Test fun inFlightCameraControlNeverStartsBackgroundCapture() {
        val call = BackgroundCall("call")
        call.pause { 0 }
        call.setCamera(true) { error("Background") }
        call.setCamera(false) { error("Background") }
        call.foreground()
        assertTrue(call.restore { error("Last request was off") })
        call.pause { error("Already off") }
        call.setCamera(true) { error("Enable only on return") }
        call.foreground()
        var restored = false
        assertTrue(call.restore { restored = it; 0 })
        assertTrue(restored)
    }

    @Test fun delayedServiceReadyCanOnlyRetainThePausedTicket() {
        val call = BackgroundCall("call")
        call.joined = true
        call.pause { 0 }
        assertFalse(call.retain(serviceActive = false))
        val ready = { view: Map<*, *> -> call.eligible(view) && call.retain(serviceActive = true) }
        assertFalse(ready(snapshot + ("sessionId" to "next")))
        assertTrue(ready(snapshot))
        assertTrue(call.audioOnly)
        call.foreground()
        assertFalse(ready(snapshot))
    }

    @Test fun cameraStopFailureCannotReportBackgroundSuccess() {
        val call = BackgroundCall("call")
        assertEquals(-1, call.setCamera(false) { -1 })
        assertFalse(call.pause { -2 })
        assertFalse(call.pause { throw IllegalStateException() })
        assertFalse(call.retain(serviceActive = true))
        assertFalse(call.paused)
    }

    @Test fun failedResumeCanRetryUnlessUserTurnsCameraOff() {
        val call = BackgroundCall("call")
        call.pause { 0 }
        call.foreground()
        assertFalse(call.restore { -1 })
        assertTrue(call.restore { assertTrue(it); 0 })
        call.pause { 0 }
        call.foreground()
        assertFalse(call.restore { -1 })
        call.setCamera(false) { 0 }
        assertTrue(call.restore { error("Camera was disabled while waiting to retry") })
    }
}
