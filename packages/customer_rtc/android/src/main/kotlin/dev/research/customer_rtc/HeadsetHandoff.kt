package dev.research.customer_rtc

internal fun isHeadset(route: Any?) = route == "wired" || route == "bluetooth"

/** One call's active headset. Keep the controls locked across a transient built-in
 * route while the system hands audio from one accessory to another. */
internal class HeadsetHandoff {
    var route: String? = null
        private set
    var pending: Runnable? = null
        private set

    fun attach(headset: String) {
        route = headset
        pending = null
    }

    fun verifyRemoval(canRestore: () -> Boolean, restore: () -> Unit): Runnable? {
        if (route == null || pending != null || !canRestore()) return null
        return object : Runnable {
            override fun run() {
                if (pending !== this) return
                pending = null
                if (!canRestore()) return
                route = null
                restore()
            }
        }.also { pending = it }
    }
}
