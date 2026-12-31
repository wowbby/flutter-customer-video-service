package dev.research.customer_rtc

import android.graphics.drawable.ColorDrawable
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.TextView
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Test

class CallPresentationTest {
    private fun visible(view: View): List<View> {
        if (view.visibility != View.VISIBLE || view.alpha == 0f) return emptyList()
        return if (view is ViewGroup) listOf(view) +
            (0 until view.childCount).flatMap { visible(view.getChildAt(it)) } else listOf(view)
    }

    @Test fun speakerFollowsLatestTapWhileBuiltInRouteLagsAndKeepsAccessoryLabels() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        var result: Result<Unit> = Result.success(Unit)
        instrumentation.runOnMainSync {
            result = runCatching {
                val root = FrameLayout(instrumentation.targetContext)
                val actions = mutableListOf<String>()
                val presenter = NativeCallWindow(root) { _, action -> actions.add(action) }
                try {
                    root.layout(0, 0, root.context.pixels(375), root.context.pixels(812))
                    fun show(on: Boolean, route: String, canControl: Boolean = true) {
                        presenter.update(mapOf("sessionId" to "test", "mode" to "full",
                            "showsCallSurface" to true, "canControl" to canControl,
                            "speaker" to on, "audioRoute" to route), SystemClock.elapsedRealtime())
                    }
                    show(false, "earpiece")
                    val speaker = visible(root).single { it.contentDescription == "扬声器已关" }
                    fun checkButton(label: String, enabled: Boolean = true) {
                        assertSame(speaker, visible(root).single { it.contentDescription == label })
                        assertEquals(label, visible(speaker).filterIsInstance<TextView>().single().text.toString())
                        assertEquals(enabled, speaker.isEnabled)
                        if (enabled) assertTrue(speaker.isClickable)
                    }

                    checkButton("扬声器已关")
                    assertTrue(speaker.performClick())
                    show(true, "earpiece")
                    checkButton("扬声器已开")
                    assertTrue(speaker.performClick())
                    show(false, "speaker")
                    checkButton("扬声器已关")
                    repeat(2) { assertTrue(speaker.performClick()) }
                    assertEquals(List(4) { "toggleSpeaker" }, actions)

                    show(true, "bluetooth")
                    checkButton("蓝牙设备", enabled = false)
                    speaker.performClick()
                    show(false, "wired")
                    checkButton("有线耳机", enabled = false)
                    speaker.performClick()
                    assertEquals(4, actions.size)
                    show(true, "speaker")
                    checkButton("扬声器已开")
                    assertTrue(speaker.performClick())
                    assertEquals(5, actions.size)
                    show(true, "speaker", canControl = false)
                    checkButton("扬声器已开", enabled = false)
                } finally {
                    presenter.close()
                }
            }
        }
        result.getOrThrow()
    }

    @Test fun oneClockAndAlignedControlsAcrossSwapsAndMini() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        var result: Result<Unit> = Result.success(Unit)
        instrumentation.runOnMainSync {
            result = runCatching {
                val root = FrameLayout(instrumentation.targetContext)
                val presenter = NativeCallWindow(root) { _, _ -> }
                try {
                    fun layout() {
                        root.measure(View.MeasureSpec.makeMeasureSpec(root.context.pixels(375), View.MeasureSpec.EXACTLY),
                            View.MeasureSpec.makeMeasureSpec(root.context.pixels(812), View.MeasureSpec.EXACTLY))
                        root.layout(0, 0, root.measuredWidth, root.measuredHeight)
                    }
                    fun show(local: Boolean, rotated: Boolean, mini: Boolean = false) {
                        presenter.update(mapOf("sessionId" to "test", "mode" to if (mini) "mini" else "full",
                            "cameraEnabled" to true, "primaryVideo" to if (local) "local" else "remote",
                            "rotated" to rotated, "showsCallSurface" to true, "canControl" to true,
                            "remoteVideo" to true, "connectedDurationMs" to 6000, "quality" to "hd",
                            "speaker" to true, "audioRoute" to "earpiece"), SystemClock.elapsedRealtime())
                        layout()
                    }
                    fun clock() = visible(root).filterIsInstance<TextView>().single {
                        it.text.matches(Regex("\\d\\d:\\d\\d"))
                    }
                    fun centerY(view: View) = view.top + view.height / 2f

                    layout()
                    show(local = false, rotated = false)
                    val first = clock()
                    val headerY = centerY(first) + (first.parent as View).top
                    val quality = visible(root).single { it.contentDescription == "清晰度，高清" }
                    assertEquals(headerY, centerY(visible(root).single { it.contentDescription == "缩小" }), 1f)
                    assertEquals(headerY, centerY(quality), 1f)
                    assertTrue(visible(root).single { it.contentDescription == "扬声器已开" }.isEnabled)
                    assertTrue(visible(root).single { it.contentDescription == "麦克风已开" }.isEnabled)
                    quality.performClick()
                    layout()
                    val line = visible(root).single { (it.background as? ColorDrawable)?.color == 0x12000000 }
                    assertEquals(root.context.pixels(20), line.left)
                    assertTrue(line.height > 0)
                    presenter.handlesBack()
                    show(local = true, rotated = true)
                    assertEquals(-90f, presenter.local.rotation, 0f)
                    presenter.updateVideoLayout("test", VideoShape(720, 1280), VideoShape(1280, 720))
                    show(local = true, rotated = true)
                    assertSame(first, clock())
                    fun screenTurn(view: View): Float =
                        view.rotation + ((view.parent as? View)?.let { screenTurn(it) } ?: 0f)
                    assertEquals(90f, screenTurn(clock()), 0f)
                    assertEquals(0f, screenTurn(presenter.local), 0f)
                    assertEquals(0f, screenTurn(presenter.remote), 0f)
                    assertEquals(-90f, presenter.remote.rotation, 0f)
                    val mainScale = presenter.local.scaleX
                    show(local = false, rotated = true)
                    assertEquals(0f, screenTurn(presenter.local), 0f)
                    assertEquals(720, presenter.local.width)
                    assertEquals(1280, presenter.local.height)
                    assertTrue(mainScale > presenter.local.scaleX)
                    assertEquals(presenter.local.scaleX, presenter.local.scaleY, 0f)
                    for (frame in listOf(VideoShape(1280, 720), VideoShape(720, 720), null)) {
                        presenter.updateVideoLayout("test", frame, VideoShape(720, 1280))
                        for (primary in listOf(true, false)) {
                            show(local = primary, rotated = true)
                            assertEquals(0f, screenTurn(presenter.local), 0f)
                            assertEquals(0f, screenTurn(presenter.remote), 0f)
                        }
                    }
                    show(local = true, rotated = false)
                    assertEquals(0f, screenTurn(presenter.local), 0f)
                    assertEquals(0f, screenTurn(presenter.remote), 0f)
                    show(local = false, rotated = false, mini = true)
                    assertEquals(0f, presenter.local.rotation, 0f)
                    assertNotSame(first, clock())
                    assertEquals(0f, root.getChildAt(0).elevation, 0f)
                } finally {
                    presenter.close()
                }
            }
        }
        result.getOrThrow()
    }
}
