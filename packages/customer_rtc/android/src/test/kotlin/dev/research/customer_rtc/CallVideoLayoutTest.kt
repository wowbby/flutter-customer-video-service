package dev.research.customer_rtc

import org.junit.Assert.*
import org.junit.Test

class CallVideoLayoutTest {
    @Test fun firstFrameFillsOnlyMissingGeometry() {
        val precise = VideoShape.fromFrame(1280, 720, 90)!!
        assertEquals(VideoShape(1280, 720), VideoShape.firstFrame(null, 1280, 720))
        assertSame(precise, VideoShape.firstFrame(precise, 1280, 720))
        assertNull(VideoShape.firstFrame(null, 0, 720))
    }

    @Test fun frameRotationDeterminesDisplayDimensions() {
        val portrait = VideoShape.fromFrame(1280, 720, 90)!!
        assertEquals(VideoShape(1280, 720), VideoShape.fromFrame(1280, 720, 0))
        assertEquals(VideoShape(720, 1280), portrait)
        assertEquals(portrait, VideoShape.fromFrame(1280, 720, 270))
        assertNull(VideoShape.fromFrame(0, 720, 90))
        assertNull(VideoShape.fromFrame(1280, 720, 45))
    }

    @Test fun panelCompensationDoesNotDependOnStreamAspect() {
        for (shape in listOf(VideoShape(720, 1280), VideoShape(1280, 720), VideoShape(720, 720))) {
            for ((w, h) in listOf(2400 to 1080, 252 to 450)) {
                assertEquals(shape.coverScale(h, w, 0), shape.coverScale(w, h, -90), 0f)
            }
        }
    }

    @Test fun peerTracksGripIndependentlyOfButtonsAndSystemRotation() {
        var upright = 0
        for ((reading, expected) in listOf(-1 to 0, 0 to 0, 315 to 0, 270 to 90,
            300 to 90, -1 to 90, 315 to 90, 350 to 0, 90 to -90, 180 to 180)) {
            upright = uprightPeerAngle(reading, 0, upright)
            assertEquals(expected, upright)
        }
        assertEquals(0, uprightPeerAngle(270, 1, 90))
        assertEquals(0, uprightPeerAngle(90, 3, -90))
        assertEquals(0, uprightPeerAngle(180, 2, 180))
    }

    @Test fun landscapeFollowsTheViewingSideAndKeepsTheCameraStable() {
        var panel = 0
        for ((grip, expected) in listOf(0 to 90, 90 to 90, 0 to 90, -90 to -90, 0 to -90,
            180 to -90, 90 to 90)) {
            panel = landscapeTurn(grip, panel)
            assertEquals(expected, panel)
            val camera = -panel
            val peer = grip - panel
            assertEquals(0, panel + camera)
            assertEquals(grip, panel + peer)
        }
        assertEquals(-90, landscapeTurn(-90, 0))
    }

    @Test fun swappingOnlyChangesTheUniformCropScale() {
        for (rotation in listOf(0, -90, 90, 180, -180)) {
            val video = VideoShape(720, 1280)
            for ((w, h) in listOf(1080 to 2373, 252 to 450, 2373 to 1080, 1080 to 2373)) {
                val scale = video.coverScale(w, h, rotation)
                val usedWidth = scale * if (rotation % 180 == 0) video.width else video.height
                val usedHeight = scale * if (rotation % 180 == 0) video.height else video.width
                assertTrue(usedWidth >= w - .01f && usedHeight >= h - .01f)
                assertTrue(kotlin.math.abs(usedWidth - w) < .01f || kotlin.math.abs(usedHeight - h) < .01f)
            }
        }
    }

    @Test fun headerCenterUsesFullPanelAndMovesAllControlsTogether() {
        assertEquals(66, headerCenter(66, 24, 28, 105))
        assertEquals(48, headerCenter(66, 24, 28, 76))
        assertEquals(24, headerCenter(10, 24, 28, 52))
    }
}
