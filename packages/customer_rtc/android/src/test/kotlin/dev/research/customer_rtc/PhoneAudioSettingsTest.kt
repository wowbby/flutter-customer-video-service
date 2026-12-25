package dev.research.customer_rtc

import org.junit.Assert.*
import org.junit.Test

class PhoneAudioSettingsTest {
    @Test fun missedCallKeepsMutedMicAndRestoresSelectedEarpiece() {
        val audio = PhoneAudioSettings()
        audio.setMuted(true, false, { error("No capture restart expected") }) { 0 }
        audio.speaker = false
        val mic = mutableListOf<Boolean>()
        val volume = mutableListOf<Int>()
        val speaker = mutableListOf<Boolean>()
        for (ringing in listOf(true, false)) {
            assertTrue(audio.adjust(ringing, { mic.add(it); 0 }, { volume.add(it); 0 },
                { false }, { speaker.add(it); 0 }))
        }
        assertEquals(listOf(true, true), mic)
        assertEquals(listOf(0, 100), volume)
        assertEquals(listOf(false), speaker)
    }

    @Test fun unmuteRequestedWhileRingingWaitsForIdleAndKeepsExternalAudioRoute() {
        val audio = PhoneAudioSettings()
        audio.setMuted(true, false, { error("No capture restart expected") }) { 0 }
        audio.setMuted(false, true, { error("No capture restart expected") }) { assertTrue(it); 0 }
        audio.speaker = false
        assertTrue(audio.adjust(false, { assertFalse(it); 0 }, { assertEquals(100, it); 0 },
            { assertFalse(it); true }, { error("Keep attached headset") }))
    }

    @Test fun failedControlKeepsPreviousPreferenceAndRecoveryAttemptsAllAudioControls() {
        val audio = PhoneAudioSettings()
        audio.setMuted(true, false, { error("No capture restart expected") }) { 0 }
        audio.setMuted(false, false, { error("No capture restart expected") }) { -1 }
        var restoredPlayback = false
        var restoredRoute = false
        assertFalse(audio.adjust(false, { assertTrue(it); throw IllegalStateException() },
            { restoredPlayback = it == 100; 0 }, { false }, { restoredRoute = it; 0 }))
        assertTrue(restoredPlayback)
        assertTrue(restoredRoute)
    }

    @Test fun recorderInterruptionWithoutPhoneCallWaitsForEncodingDespiteSuccessfulEnable() {
        val audio = PhoneAudioSettings()
        val requests = mutableListOf<Boolean>()
        val switch: (Boolean) -> Int = { requests.add(it); 0 }
        audio.captureLost(0)
        assertEquals(500L, audio.retryDelay(true))
        audio.restoreCapture(500, true, { 0 }, enable = switch)
        assertEquals(3000L, audio.retryDelay(true))
        audio.captureLost(3100) // delayed duplicate from the same failure
        assertFalse(audio.sentAudio(3200, 48000, 36))
        audio.restoreCapture(3500, true, { 0 }, enable = switch)
        audio.restoreCapture(6500, true, { 0 }, enable = switch)
        audio.captureLost(10100)
        audio.restoreCapture(12500, true, { 0 }, enable = switch)
        assertEquals(listOf(true, true, false, true, true), requests)
        assertTrue(audio.encoded())
        assertNull(audio.retryDelay(true))
        assertFalse(audio.encoded())
    }

    @Test fun statsBeforeSuccessfulEnableAndStaleOrEmptyStatsCannotClearFailure() {
        val audio = PhoneAudioSettings()
        audio.captureLost(0)
        audio.restoreCapture(0, true, { 0 }) { -3 }
        assertFalse(audio.sentAudio(5000, 48000, 36))
        audio.restoreCapture(5000, true, { 0 }) { 0 }
        assertFalse(audio.sentAudio(6999, 48000, 36))
        assertFalse(audio.sentAudio(7001, 48000, 0))
        assertFalse(audio.sentAudio(7001, 0, 36))
        assertTrue(audio.sentAudio(7100, 48000, 36))
        assertNull(audio.retryDelay(true))
        assertFalse(audio.sentAudio(7300, 48000, 36))
    }

    @Test fun failedPublicationSurvivesEncodingAndRetriesOnlyUntilConfirmed() {
        val audio = PhoneAudioSettings()
        audio.captureLost(0)
        var publications = 0
        audio.restoreCapture(500, true, { publications++; -1 }) { 0 }
        assertFalse(audio.encoded())
        audio.restoreCapture(3500, true, { publications++; 0 }) { 0 }
        assertTrue(audio.encoded())
        audio.restoreCapture(6500, true, { publications++; 0 }) { error("Already healthy") }
        assertEquals(2, publications)
    }

    @Test fun permissionLossOrLeaveStopsRetriesAndLateStats() {
        val audio = PhoneAudioSettings()
        audio.captureLost(0)
        audio.restoreCapture(500, true, { 0 }) { 0 }
        audio.stopRecovery()
        assertNull(audio.retryDelay(true))
        assertFalse(audio.sentAudio(5000, 48000, 36))
        audio.restoreCapture(7000, true, { error("Stopped") }) { error("Stopped") }
    }

    @Test fun systemPrivacyMuteDefersCaptureAndInvalidatesOldUplinkStats() {
        val audio = PhoneAudioSettings()
        audio.captureLost(0)
        audio.restoreCapture(500, true, { 0 }) { 0 }
        audio.restoreCapture(7000, true, { error("Do not publish") }, systemMuted = true) {
            error("Do not touch capture")
        }
        assertFalse(audio.sentAudio(8000, 48000, 36))
        audio.restoreCapture(10000, true, { 0 }) { assertTrue(it); 0 }
        assertTrue(audio.sentAudio(12001, 48000, 36))
    }

    @Test fun retainedBackgroundOnlyAllowsBoundedEnablesAndResumesOnForeground() {
        val audio = PhoneAudioSettings()
        audio.captureLost(0)
        repeat(3) { index ->
            assertNotNull(audio.retryDelay(false))
            audio.restoreCapture(index * 6000L, false, { 0 }) { assertTrue(it); 0 }
        }
        assertNull(audio.retryDelay(false))
        assertNotNull(audio.retryDelay(true))
        audio.suspendCapture()
        assertFalse(audio.sentAudio(20000, 48000, 36))
    }

    @Test fun captureRestartAlwaysReenablesIfStoppingCaptureThrows() {
        val audio = PhoneAudioSettings()
        audio.captureLost(0)
        audio.restoreCapture(0, true, { 0 }) { 0 }
        val requests = mutableListOf<Boolean>()
        audio.restoreCapture(7000, true, { 0 }) {
            requests.add(it)
            if (!it) throw IllegalStateException()
            0
        }
        assertEquals(listOf(false, true), requests)
        assertFalse(audio.sentAudio(7100, 48000, 36))
    }

    @Test fun failedCaptureStaysMutedUntilExplicitUnmuteAndSuccessfulRestart() {
        val audio = PhoneAudioSettings()
        audio.setMuted(true, false, { error("No capture restart expected") }) { 0 }
        audio.captureLost(0)
        assertNull(audio.retryDelay(true))
        assertFalse(audio.encoded())
        audio.restoreCapture(0, true, { error("Muted") }) { error("Do not capture for muted user") }
        assertEquals(-3, audio.setMuted(false, false, { -3 }) { error("Do not publish on failed restart") })
        assertNull(audio.retryDelay(true))
        assertEquals(0, audio.setMuted(false, false, { 0 }) { assertFalse(it); 0 })
        assertNotNull(audio.retryDelay(true))
    }
}
