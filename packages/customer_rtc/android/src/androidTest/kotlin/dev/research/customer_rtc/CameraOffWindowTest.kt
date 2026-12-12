package dev.research.customer_rtc

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.drawable.BitmapDrawable
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Test

class CameraOffWindowTest {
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
                "showsCallSurface" to true, "cameraEnabled" to local, "remoteVideo" to remote,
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
