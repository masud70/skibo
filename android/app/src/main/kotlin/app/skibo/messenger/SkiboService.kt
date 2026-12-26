package app.skibo.messenger

import android.app.Notification
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.ServiceCompat

/**
 * Keeps Skibo's process, and with it the engine in [SkiboApplication], alive
 * in the background. There is no push server to wake the phone, so this is
 * how messages and calls still arrive when Skibo is closed.
 *
 * It runs with no notification at all: an ordinary started service, which
 * Android lets keep running once the user allows Skibo to skip battery
 * optimization ("always run in the background"); without that, Android stops
 * it a minute after Skibo leaves the screen. Only during a call does it
 * become a foreground service, with the ongoing-call notification, because
 * Android requires one to keep the microphone (and camera) when the call
 * screen is not showing.
 *
 * The service lives in Skibo's own process, so once it runs it is updated
 * directly, never through another start: Android refuses to start a
 * foreground service from the background, which is exactly when a call
 * tends to end.
 */
class SkiboService : Service() {
    private var foreground = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notes = SkiboApplication.of(this).platform.notes
        // A start with startForegroundService must be answered with
        // startForeground, even if the call ended in the meantime.
        if (promised && !inCall) foreground(notes.ongoingCall(callCid, callName, callVideo), base())
        promised = false
        return if (update()) START_STICKY else START_NOT_STICKY
    }

    /** In a call: foreground, with the call's notification. Otherwise: running quietly, or stopped. */
    private fun update(): Boolean {
        val notes = SkiboApplication.of(this).platform.notes
        if (inCall) {
            val note = notes.ongoingCall(callCid, callName, callVideo)
            val mic = if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0
            val cam = if (Build.VERSION.SDK_INT >= 30 && callVideo) ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA else 0
            // Each type needs its permission granted right now; drop what Android refuses.
            for (type in listOf(base() or mic or cam, base() or mic, base())) {
                if (foreground(note, type)) return true
            }
        }
        quiet()
        if (reachable(this)) return true
        stopSelf()
        return false
    }

    private fun base() = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0

    private fun foreground(note: Notification, type: Int): Boolean = try {
        ServiceCompat.startForeground(this, Notes.ID_STATUS, note, type)
        foreground = true
        true
    } catch (_: Exception) {
        false
    }

    /** No notification: back to an ordinary service once a call is over. */
    private fun quiet() {
        if (!foreground) return
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        foreground = false
    }

    companion object {
        private const val PREFS = "skibo"
        private const val KEY_REACHABLE = "reachable"

        private var instance: SkiboService? = null
        private var promised = false
        private var inCall = false
        private var callVideo = false
        private var callName = ""
        private var callCid = ""

        fun reachable(context: Context) =
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_REACHABLE, false)

        fun setReachable(context: Context, on: Boolean) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_REACHABLE, on).apply()
            refresh(context)
            Background.check(context)
            WakeUp.plan(context)
        }

        fun call(context: Context, active: Boolean, video: Boolean, name: String, cid: String) {
            inCall = active
            callVideo = video
            callName = name
            callCid = cid
            refresh(context)
        }

        /** Brings the service in line with what is needed: running or not, and why. */
        fun refresh(context: Context) {
            val running = instance
            if (running != null) running.update()
            else if (inCall || reachable(context)) start(context)
        }

        private fun start(context: Context) {
            val intent = Intent(context, SkiboService::class.java)
            try {
                if (inCall && Build.VERSION.SDK_INT >= 26) {
                    promised = true
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (_: Exception) {
                // Android refuses a start from the background unless Skibo may
                // skip battery optimization; MainActivity starts it the next
                // time Skibo is on screen.
                promised = false
            }
        }
    }
}
