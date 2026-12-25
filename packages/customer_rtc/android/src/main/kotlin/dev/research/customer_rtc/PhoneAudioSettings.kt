package dev.research.customer_rtc

/** A ring changes RTC audio temporarily; only successful user controls change these preferences. */
internal class PhoneAudioSettings {
    private var muted = false
    var speaker = true

    var captureFailed = false
        private set
    private var attempts = 0
    private var enabledAt: Long? = null
    private var lastFailureAt = 0L
    private var restarted = false
    private var publishFailed = false

    // A busy recorder can produce several identical failures. Keep the original
    // retry deadline and the single restart budget for the whole interruption.
    fun captureLost(now: Long) {
        captureFailed = true
        lastFailureAt = now
    }

    fun suspendCapture() {
        enabledAt = null
        attempts = 0
    }

    fun stopRecovery() {
        captureFailed = false
        suspendCapture()
        restarted = false
        publishFailed = false
    }

    fun retryDelay(foreground: Boolean): Long? = when {
        !captureFailed || muted || (!foreground && attempts >= 3) -> null
        attempts == 0 -> 500L
        else -> 3000L
    }

    fun restoreCapture(now: Long, foreground: Boolean, publish: () -> Int,
                       systemMuted: Boolean = false, enable: (Boolean) -> Int) {
        if (retryDelay(foreground) == null) return
        attempts++
        if (systemMuted) {
            enabledAt = null
            return
        }
        // Re-enabling an already enabled recorder can be a no-op. Wait for
        // multiple SDK stats intervals before cycling it once in the foreground.
        if (foreground && !restarted && enabledAt?.let { now - it >= 6000L } == true) {
            restarted = true
            enabledAt = null
            adjusted { enable(false) == 0 }
        }
        if (adjusted { enable(true) == 0 }) {
            if (enabledAt == null) enabledAt = now
            // Capture and publication are distinct Agora controls. A fresh encoder
            // callback alone cannot confirm a rejected publication request.
            publishFailed = !adjusted { publish() == 0 }
        }
    }

    // An interval overlapping the failure may contain old audio. Stats prove
    // transmission, not audibility. Never infer capture loss from quiet audio.
    fun sentAudio(now: Long, sampleRate: Int, bitrate: Int): Boolean =
        sampleRate > 0 && bitrate > 0 && enabledAt?.let { now - maxOf(it, lastFailureAt) >= 2000L } == true &&
            encoded(sent = true)

    fun encoded(sent: Boolean = false): Boolean {
        if (muted || !captureFailed || (publishFailed && !sent)) return false
        stopRecovery()
        return true
    }

    fun setMuted(value: Boolean, ringing: Boolean, enableCapture: () -> Int, apply: (Boolean) -> Int): Int {
        if (!ringing && !value && captureFailed) {
            val code = enableCapture()
            if (code != 0) return code
        }
        return apply(ringing || value).also {
            if (it == 0) {
                muted = value
                if (muted) suspendCapture()
            }
        }
    }

    fun adjust(ringing: Boolean, setMicMuted: (Boolean) -> Int, setVolume: (Int) -> Int,
               keepRoute: (Boolean) -> Boolean, setSpeaker: (Boolean) -> Int): Boolean {
        // Attempt all adjustments even if one SDK call fails while audio focus changes.
        val mic = adjusted { setMicMuted(ringing || muted) == 0 }
        val playback = adjusted { setVolume(if (ringing) 0 else 100) == 0 }
        val route = ringing || adjusted { keepRoute(speaker) || setSpeaker(speaker) == 0 }
        return mic && playback && route
    }

    private inline fun adjusted(action: () -> Boolean): Boolean =
        try { action() } catch (_: RuntimeException) { false }
}
