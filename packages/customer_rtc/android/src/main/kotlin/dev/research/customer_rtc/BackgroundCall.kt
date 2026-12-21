package dev.research.customer_rtc

/** Owned by one RTC ticket. Camera preferences survive a temporary audio-only interval. */
internal class BackgroundCall(val id: String, val admittedWait: Boolean = false) {
    companion object {
        // Only a foreground preflight with a real, confirmed waiting UI can reserve audio.
        fun canReserve(id: String, snapshot: Map<*, *>, foreground: Boolean, granted: Boolean): Boolean =
            foreground && granted && snapshot["sessionId"] == id && snapshot["waitingAudio"] == true &&
                snapshot["phase"] == "waiting" && snapshot["admissionPending"] != true &&
                snapshot["probe"] != true && snapshot["businessState"] != "ended"
    }

    var joined = false
    var paused = false
        private set
    var audioOnly = false
        private set
    var cameraWanted = true
        private set
    private var needsRestore = false

    fun eligible(snapshot: Map<*, *>) = snapshot["sessionId"] == id &&
        snapshot["phase"] != "ending" && snapshot["businessState"] != "ended" &&
        snapshot["probe"] != true && snapshot["admissionPending"] != true &&
        // Dart's connection callback can precede the SDK's onJoinChannelSuccess.
        // Keep a waiting lease through that handoff, without opening the video gate.
        (((joined || admittedWait && snapshot["businessState"] == "accepted") &&
            snapshot["backgroundAudio"] == true) ||
            (admittedWait && snapshot["waitingAudio"] == true))

    fun canAnswer(snapshot: Map<*, *>, requested: Boolean, background: Boolean,
                  serviceActive: Boolean, granted: Boolean): Boolean =
        admittedWait && requested && granted && !joined && snapshot["waitingAudio"] == true && eligible(snapshot) &&
            snapshot["businessState"] == "accepted" && snapshot["phase"] == "joining" &&
            (!background || (audioOnly && serviceActive))

    // An audio-only join does not enable the video module or start a preview. Once joined,
    // the first foreground bind can enable video and publish the camera in this same channel.
    var videoDeferred = false
        private set

    fun deferVideo() {
        videoDeferred = true
        needsRestore = cameraWanted
    }

    fun activateVideo(activate: () -> Int): Boolean {
        if (!videoDeferred) return true
        if (paused || !joined || !cameraWanted || !attempt(activate)) return false
        videoDeferred = false
        needsRestore = false
        return true
    }

    fun setCamera(enabled: Boolean, apply: (Boolean) -> Int): Int {
        // Controls dispatched immediately before onStop may arrive after the host stopped.
        val code = if (paused || videoDeferred) 0 else apply(enabled)
        if (code == 0) {
            cameraWanted = enabled
            needsRestore = (paused || videoDeferred) && enabled
        }
        return code
    }

    fun pause(apply: (Boolean) -> Int) = pause(true, apply)

    fun pause(hasEngine: Boolean, apply: (Boolean) -> Int): Boolean {
        if (paused) return true
        if (hasEngine && !videoDeferred && cameraWanted && !attempt { apply(false) }) return false
        paused = true
        needsRestore = hasEngine && cameraWanted
        return true
    }

    fun retain(serviceActive: Boolean): Boolean {
        if (!serviceActive || !paused || audioOnly) return false
        audioOnly = true
        return true
    }

    fun foreground() {
        paused = false
        audioOnly = false
    }

    fun restore(apply: (Boolean) -> Int): Boolean {
        if (paused || videoDeferred || !needsRestore) return true
        if (!attempt { apply(true) }) return false
        needsRestore = false
        return true
    }

    private inline fun attempt(action: () -> Int): Boolean =
        try { action() == 0 } catch (_: RuntimeException) { false }
}
