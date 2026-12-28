package dev.research.customer_rtc

import kotlin.math.max

/** The texture uses the stream's displayed dimensions, independent of main/inset role. */
internal data class VideoShape(val width: Int, val height: Int) {
    companion object {
        // First-frame callbacks may arrive after a size event with rotation metadata.
        fun firstFrame(current: VideoShape?, width: Int, height: Int): VideoShape? =
            current ?: fromFrame(width, height, 0)

        fun fromFrame(width: Int, height: Int, rotation: Int): VideoShape? {
            if (width <= 0 || height <= 0 || rotation % 90 != 0) return null
            return if (rotation % 180 != 0) VideoShape(height, width) else VideoShape(width, height)
        }
    }

    fun coverScale(targetWidth: Int, targetHeight: Int, rotation: Int): Float {
        val swap = rotation % 180 != 0
        return max(targetWidth.toFloat() / (if (swap) height else width),
            targetHeight.toFloat() / (if (swap) width else height))
    }
}

// OrientationEventListener measures clockwise from the device's natural top.
// Ignore flat readings and leave a dead band between the four stable grips.
internal fun uprightPeerAngle(degrees: Int, displayRotation: Int, previous: Int): Int {
    if (degrees !in 0..359) return previous
    return when ((degrees + displayRotation * 90) % 360) {
        in 0..30, in 330..359 -> 0
        in 60..120 -> -90
        in 150..210 -> 180
        in 240..300 -> 90
        else -> previous
    }
}

// Enter landscape immediately, then preserve its side while passing through
// portrait. Only an explicit button press exits landscape.
internal fun landscapeTurn(upright: Int, previous: Int): Int = when (upright) {
    -90, 90 -> upright
    else -> if (previous == -90) -90 else 90
}

/** Move the whole top row above an inset that was moved up on a short display. */
internal fun headerCenter(preferred: Int, halfTarget: Int, cardClearance: Int, cardTop: Int): Int =
    minOf(preferred, cardTop - cardClearance).coerceAtLeast(halfTarget)
