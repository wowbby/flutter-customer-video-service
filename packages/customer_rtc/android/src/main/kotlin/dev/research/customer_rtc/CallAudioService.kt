package dev.research.customer_rtc

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log

/** The process has at most one native RTC engine. All lease transitions run on the main thread. */
class CallAudioService : Service() {
    internal class Lease(val generation: Long, var waiting: Boolean, val ready: () -> Unit, val lost: () -> Unit) {
        var service: CallAudioService? = null
        val running: Boolean get() = service != null
        val current: Boolean get() = owner === this

        fun connected() {
            if (!current || !waiting) return
            waiting = false
            service?.updateNotification()
        }

        fun release() {
            if (owner !== this) return
            owner = null
            // An undelivered start will reject this generation in onStartCommand.
            service?.stopSelf()
            service = null
        }
    }

    companion object {
        private const val CHANNEL = "customer_rtc_voice"
        private const val NOTIFICATION = 0x63727463
        private const val GENERATION = "generation"
        private var serial = 0L
        private var owner: Lease? = null

        internal fun request(context: Context, waiting: Boolean, ready: () -> Unit, lost: () -> Unit): Lease {
            val lease = Lease(++serial, waiting, ready, lost)
            if (owner != null || (Build.VERSION.SDK_INT >= 23 &&
                    context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)) {
                return lease
            }
            owner = lease
            val intent = Intent(context, CallAudioService::class.java).putExtra(GENERATION, lease.generation)
            try {
                // Acquire the microphone service while visible, before onStop. No audio is
                // captured by this service. Only an answered session may create an RTC engine.
                val component = if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
                    else context.startService(intent)
                if (component == null) owner = null
            } catch (_: RuntimeException) {
                owner = null
                Log.w("CustomerRtc", "Unable to start the call audio service")
            }
            return lease
        }
    }

    private var serving: Lease? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val lease = owner
        val matches = lease != null && intent?.getLongExtra(GENERATION, -1) == lease.generation
        try {
            // Even if a quick cancellation beat delivery, satisfy Android's foreground
            // promotion deadline before stopping. Never attach a stale generation.
            val notification = callNotification(lease?.waiting)
            if (Build.VERSION.SDK_INT >= 30) {
                val types = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                startForeground(NOTIFICATION, notification, types)
            } else {
                startForeground(NOTIFICATION, notification)
            }
            if (!matches || lease == null) {
                if (lease == null) stopSelfResult(startId)
                return START_NOT_STICKY
            }
            serving = lease
            lease.service = this
        } catch (_: RuntimeException) {
            Log.w("CustomerRtc", "Microphone foreground service unavailable")
            if (matches || lease == null) {
                owner = null
                stopSelfResult(startId)
                lease?.lost?.invoke()
            }
            return START_NOT_STICKY
        }
        lease.ready()
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        val lease = serving
        serving = null
        if (lease != null && owner === lease) {
            owner = null
            lease.service = null
            lease.lost()
        }
        super.onDestroy()
    }

    private fun updateNotification() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED) return
        try {
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            manager.notify(NOTIFICATION, callNotification(false))
        } catch (_: RuntimeException) {
            Log.w("CustomerRtc", "Unable to update the call notification")
        }
    }

    @Suppress("DEPRECATION")
    private fun callNotification(waiting: Boolean?): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            val notifications = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notifications.createNotificationChannel(
                NotificationChannel(CHANNEL, "视频客服通话", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, CHANNEL)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        packageManager.getLaunchIntentForPackage(packageName)?.let { launch ->
            val flags = if (Build.VERSION.SDK_INT >= 23) PendingIntent.FLAG_IMMUTABLE else 0
            builder.setContentIntent(PendingIntent.getActivity(this, NOTIFICATION, launch, flags))
        }
        return builder.setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setContentTitle(when (waiting) {
                true -> "正在等待视频客服接听"
                false -> "视频客服通话中"
                null -> "视频客服"
            })
            .setContentText(if (waiting == true) "接通后可在后台语音通话，点击返回" else "点击返回通话")
            .setCategory(Notification.CATEGORY_CALL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }
}
