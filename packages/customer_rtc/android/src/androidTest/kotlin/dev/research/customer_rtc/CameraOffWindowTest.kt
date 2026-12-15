package dev.research.customer_rtc

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.drawable.BitmapDrawable
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Test

class CameraOffWindowTest {
    @Test fun cancelledMiniDragDocksWithoutRestoring() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        var result: Result<Unit> = Result.success(Unit)
        instrumentation.runOnMainSync { result = runCatching { verifyMiniDrag(instrumentation.targetContext) } }
        result.getOrThrow()
    }

    internal fun verifyMiniDrag(context: Context) {
        val root = FrameLayout(context)
        val actions = mutableListOf<String>()
        val presenter = NativeCallWindow(root) { _, action -> actions.add(action) }
        fun show(session: String) {
            presenter.update(mapOf("sessionId" to session, "mode" to "mini", "awaitingAnswer" to true),
                SystemClock.elapsedRealtime())
            root.measure(View.MeasureSpec.makeMeasureSpec(context.pixels(360), View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(context.pixels(700), View.MeasureSpec.EXACTLY))
            root.layout(0, 0, root.measuredWidth, root.measuredHeight)
        }
        try {
            root.layout(0, 0, context.pixels(360), context.pixels(700))
            show("first")
            val panel = root.getChildAt(0)
            val card = visibleTree(panel).single { it.contentDescription == "等待接听，恢复全屏" }
            val right = panel.translationX
            val time = SystemClock.uptimeMillis()
            fun touch(action: Int, x: Float = right) {
                val event = MotionEvent.obtain(time, SystemClock.uptimeMillis(), action, x, 20f, 0)
                try { card.dispatchTouchEvent(event) } finally { event.recycle() }
            }
            touch(MotionEvent.ACTION_DOWN)
            touch(MotionEvent.ACTION_MOVE, root.width / 4f)
            assertEquals(root.width / 4f, panel.translationX, 1f)
            touch(MotionEvent.ACTION_CANCEL)
            assertEquals(context.pixels(16).toFloat(), panel.translationX, 1f)
            touch(MotionEvent.ACTION_DOWN)
            touch(MotionEvent.ACTION_CANCEL)
            touch(MotionEvent.ACTION_DOWN)
            show("next")
            touch(MotionEvent.ACTION_UP)
            assertTrue(actions.isEmpty())
            touch(MotionEvent.ACTION_DOWN)
            touch(MotionEvent.ACTION_UP)
            assertEquals(listOf("restore"), actions)
        } finally {
            presenter.close()
        }
    }

    @Test fun cameraFallbacksFollowThePrimaryRoleWithoutCoveringLiveVideo() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        var result: Result<Unit> = Result.success(Unit)
        instrumentation.runOnMainSync { result = runCatching { verifyFallbacks(instrumentation.targetContext) } }
        result.getOrThrow()
    }

    internal fun verifyFallbacks(context: Context) {
        val root = FrameLayout(context)
        val presenter = NativeCallWindow(root) { _, _ -> }
        val width = 900
        val height = 1600
        val asset = (context.getDrawable(R.drawable.call_camera_off_background) as BitmapDrawable).bitmap
        fun layout() {
            root.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
            root.layout(0, 0, width, height)
        }
        fun show(primary: String, local: Boolean, remote: Boolean, mode: String = "full"): List<View> {
            presenter.update(mapOf("sessionId" to "test", "mode" to mode, "primaryVideo" to primary,
                "showsCallSurface" to true, "canControl" to true, "cameraEnabled" to local, "remoteVideo" to remote,
                "miniRemoteVideo" to remote, "connectedDurationMs" to 1000), SystemClock.elapsedRealtime())
            layout()
            return visibleTree(root)
        }
        fun backgrounds(views: List<View>) = views.filterIsInstance<ImageView>().filter {
            (it.drawable as? BitmapDrawable)?.bitmap === asset
        }
        fun userCard(views: List<View>) = views.single { it.contentDescription == "本机摄像头已关闭" } as FrameLayout
        fun checkPrimaryBlur(views: List<View>) {
            val background = backgrounds(views).single()
            assertEquals(width, background.width)
            assertEquals(height, background.height)
            assertEquals(ImageView.ScaleType.CENTER_CROP, background.scaleType)
        }

        try {
            layout()
            assertTrue(backgrounds(show("remote", local = true, remote = true)).isEmpty())

            val localOff = show("remote", local = false, remote = true)
            assertTrue(backgrounds(localOff).isEmpty())
            assertFalse(localOff.single { it.contentDescription == "翻转摄像头" }.isEnabled)
            val inset = userCard(localOff)
            assertTrue(inset.width < width && inset.height < height)
            val colors = Bitmap.createBitmap(inset.width, inset.height, Bitmap.Config.ARGB_8888)
            inset.background.setBounds(0, 0, inset.width, inset.height)
            inset.background.draw(Canvas(colors))
            val top = colors.getPixel(inset.width / 2, 1)
            val bottom = colors.getPixel(inset.width / 2, inset.height - 2)
            assertTrue("Inset keeps the teal gradient above the timer", Color.green(top) > Color.green(bottom) &&
                Color.green(bottom) > Color.red(bottom))
            assertTrue(visibleTree(inset).filterIsInstance<ImageView>().any { it.drawable != null })

            val remoteOff = show("remote", local = true, remote = false)
            checkPrimaryBlur(remoteOff)
            assertTrue(remoteOff.single { it.contentDescription == "翻转摄像头" }.isEnabled)
            assertTrue(remoteOff.none { it.contentDescription == "本机摄像头已关闭" })
            checkPrimaryBlur(show("remote", local = false, remote = false))
            val swapped = show("local", local = false, remote = false)
            checkPrimaryBlur(swapped)
            assertEquals(width, userCard(swapped).width)
            assertTrue(backgrounds(show("local", local = true, remote = false)).isEmpty())
            assertTrue(backgrounds(show("remote", local = false, remote = false, mode = "mini")).isEmpty())
        } finally {
            presenter.close()
        }
    }

    private fun visibleTree(view: View): List<View> {
        if (view.visibility != View.VISIBLE || view.alpha == 0f) return emptyList()
        val children = if (view is ViewGroup) (0 until view.childCount).flatMap { visibleTree(view.getChildAt(it)) }
            else emptyList()
        return listOf(view) + children
    }
}
