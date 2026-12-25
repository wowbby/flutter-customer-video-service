package dev.research.customer_rtc

/** One pending built-in route change. A successful command alone is not a routing event. */
internal class SpeakerSwitch(
    private val speaker: Boolean,
    private val active: () -> Boolean,
    private val readSpeaker: () -> Boolean?,
    private val apply: (Boolean) -> Int,
    private val schedule: (Runnable) -> Unit,
    private val complete: (Int) -> Unit
) : Runnable {
    private var attempts = 0
    private var lastCode = -1
    private var finished = false

    fun start() {
        if (finished) return
        if (!active()) return cancel()
        attempts++
        lastCode = try { apply(speaker) } catch (_: RuntimeException) { -1 }
        schedule(this)
    }

    fun observed(route: String) {
        if (finished) return
        if (!active() || route == "wired" || route == "bluetooth") return cancel()
        if (route == (if (speaker) "speaker" else "earpiece")) finish(0)
    }

    override fun run() {
        if (finished) return
        if (!active()) return cancel()
        // Do not switch away from an accessory, even if it arrived mid-retry.
        val current = try { readSpeaker() } catch (_: RuntimeException) { null } ?: return cancel()
        if (current == speaker) return finish(0)
        if (attempts >= 3) return cancel()
        start()
    }

    fun cancel() = finish(if (lastCode == 0) -1 else lastCode)

    private fun finish(code: Int) {
        if (finished) return
        finished = true
        complete(code)
    }
}
