package dev.research.customer_rtc

import org.junit.Assert.*
import org.junit.Test

class HeadsetHandoffTest {
    private val handoff = HeadsetHandoff()
    private val audio = PhoneAudioSettings().apply { speaker = false }
    private var eligible = true
    private val commands = mutableListOf<Boolean>()

    private fun checkRemoval() = handoff.verifyRemoval({ eligible }) {
        audio.speaker = true
        commands.add(true)
    }

    @Test fun onlyUnplugResetsTheManuallySelectedReceiverAndOnlyOnce() {
        assertNull(checkRemoval())
        assertFalse(audio.speaker)
        handoff.attach("bluetooth")
        val removal = checkRemoval()!!
        assertNull(checkRemoval())
        assertEquals("bluetooth", handoff.route)
        removal.run()
        removal.run()
        assertTrue(audio.speaker)
        assertNull(handoff.route)
        assertNull(checkRemoval())
        assertEquals(listOf(true), commands)
    }

    @Test fun accessoryHandoffAndFastReconnectInvalidateAnEarlierCheck() {
        handoff.attach("bluetooth")
        val old = checkRemoval()!!
        handoff.attach("wired")
        old.run()
        assertEquals("wired", handoff.route)
        val wired = checkRemoval()!!
        handoff.attach("wired")
        wired.run()
        assertEquals("wired", handoff.route)
        assertTrue(commands.isEmpty())
    }

    @Test fun deferWhileBlockedAndCheckAgainBeforeApplying() {
        handoff.attach("wired")
        eligible = false
        assertNull(checkRemoval())
        eligible = true
        val check = checkRemoval()!!
        eligible = false
        check.run()
        assertTrue(commands.isEmpty())
        assertEquals("wired", handoff.route)
        eligible = true
        checkRemoval()!!.run()
        assertEquals(listOf(true), commands)
        check.run()
        assertEquals(listOf(true), commands)
    }

    @Test fun queuedUserTapAndPendingRetryCannotOverrideAHeadset() {
        val results = mutableListOf<Int>()
        fun request() = SpeakerSwitch(false, { handoff.route == null }, { true }, {
            commands.add(it)
            0
        }, {}, { results.add(it) })
        val inFlight = request()
        inFlight.start()
        handoff.attach("bluetooth")
        inFlight.run()
        request().start()
        assertEquals(listOf(false), commands)
        assertEquals(2, results.size)
        assertTrue(results.none { it == 0 })
    }
}
