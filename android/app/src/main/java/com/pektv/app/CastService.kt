package com.pektv.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log

/**
 * "Play on TV" (flutter_ui/lib/src/cast.dart): while a film from this phone plays on a TV, the phone streams the file to it
 * (cast_server.dart). This foreground service keeps that going with the screen off or the app in the background: a
 * notification ("Playing on Living room TV") and CPU + Wi-Fi locks. It does no work itself; the Flutter side starts it when a
 * cast begins and stops it when the cast ends.
 */
class CastService : Service() {

    companion object {
        private const val CHANNEL = "pek_cast"
        private const val NOTIF_ID = 4722
        private const val LOCK_MAX_MS = 6 * 60 * 60 * 1000L   // a long film plus a margin; renewed on every start

        @Volatile private var title = ""
        @Volatile private var device = ""

        fun start(ctx: Context, title: String, device: String) {
            this.title = title.take(200)
            this.device = device.take(100)
            try {
                ctx.startForegroundService(Intent(ctx, CastService::class.java))
            } catch (t: Throwable) {
                Log.w("PEK", "cast service could not start", t)   // e.g. started from the background on Android 12+
            }
        }

        fun stop(ctx: Context) {
            try { ctx.stopService(Intent(ctx, CastService::class.java)) } catch (t: Throwable) { /* not running */ }
        }
    }

    private var wake: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL, "Play on TV", NotificationManager.IMPORTANCE_LOW).apply {
                setShowBadge(false)
                description = "Shown while a film from this phone is playing on a TV"
            })
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val open = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }
        val n = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_music)
            .setContentTitle(if (device.isEmpty()) "Playing on TV" else "Playing on $device")
            .setContentText(title)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .build()
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
            } else {
                startForeground(NOTIF_ID, n)
            }
        } catch (t: Throwable) {
            Log.w("PEK", "cast service could not go foreground", t)
        }
        setLocks(true)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        setLocks(false)
        try { stopForeground(STOP_FOREGROUND_REMOVE) } catch (t: Throwable) { /* ignore */ }
        super.onDestroy()
    }

    // PEK TV was swiped away: the stream is gone with it.
    override fun onTaskRemoved(rootIntent: Intent?) {
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    @Suppress("DEPRECATION")
    private fun setLocks(on: Boolean) {
        try {
            if (on) {
                if (wake == null) {
                    val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                    wake = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pektv:cast").apply { setReferenceCounted(false) }
                }
                wake?.acquire(LOCK_MAX_MS)
                if (wifi == null) {
                    val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                    wifi = wm?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "pektv:cast")?.apply { setReferenceCounted(false) }
                }
                wifi?.let { if (!it.isHeld) it.acquire() }
            } else {
                wake?.let { if (it.isHeld) it.release() }
                wifi?.let { if (it.isHeld) it.release() }
            }
        } catch (t: Throwable) {
            Log.w("PEK", "cast lock failed", t)
        }
    }
}
