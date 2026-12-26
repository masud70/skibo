package app.skibo.messenger

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.RemoteInput

/** Notification buttons (reply, mark as read, decline, hang up) and swipes. */
class NotificationReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val platform = SkiboApplication.of(context).platform
        val cid = intent.getStringExtra(Notes.EXTRA_CID)
        when (intent.action) {
            Notes.ACTION_REPLY -> {
                val text = RemoteInput.getResultsFromIntent(intent)?.getCharSequence(Notes.KEY_REPLY)?.toString()
                if (cid != null && !text.isNullOrBlank()) {
                    platform.invoke("reply", mapOf("cid" to cid, "text" to text))
                }
                if (cid != null) platform.notes.cancelChat(cid)
            }
            Notes.ACTION_READ -> if (cid != null) {
                platform.invoke("read", cid)
                platform.notes.cancelChat(cid)
            }
            Notes.ACTION_DECLINE -> {
                platform.ringer.stop()
                platform.notes.cancelIncomingCall()
                platform.invoke("call", "decline")
            }
            Notes.ACTION_HANGUP -> platform.invoke("call", "hangup")
            Notes.ACTION_DISMISSED -> {
                val tag = intent.getStringExtra(Notes.EXTRA_TAG)
                if (cid != null && tag != null) platform.notes.dismissed(tag, cid)
            }
        }
    }
}

/** After a restart or an update, become reachable again if the user wants that. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_TIME_CHANGED, Intent.ACTION_TIMEZONE_CHANGED -> {
                BackupJob.clockChanged(context)
                SkiboApplication.of(context).platform.invoke("backupDue", 0)
            }
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
                // Creating the application already started the engine; keep the process.
                SkiboService.refresh(context)
                Background.check(context)
                WakeUp.plan(context)
            }
        }
    }
}

/** Time to look whether someone rang (see [WakeUp]). */
class WakeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = WakeUp.now(context)
}

/**
 * A sleeping phone's clocks stand still, Skibo's too. So Android wakes it
 * every quarter of an hour for a few seconds, to look whether a contact rang
 * or left a message. If Android had stopped Skibo, this starts it again.
 *
 * Only while Skibo may stay reachable in the background. In its deepest sleep
 * Android lets the alarm through every quarter of an hour at most.
 */
object WakeUp {
    private const val EVERY = 15 * 60 * 1000L
    private const val AT_MOST = 30 * 1000L
    private var lock: PowerManager.WakeLock? = null

    fun now(context: Context) {
        val held = lock ?: context.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "skibo:wake")
            .apply { setReferenceCounted(false) }
            .also { lock = it }
        held.acquire(AT_MOST)
        Background.check(context)
        SkiboApplication.of(context).platform.invoke("wake")
        plan(context)
    }

    /** Dart has looked: the phone may sleep on. */
    fun done() {
        lock?.let { if (it.isHeld) it.release() }
    }

    /** Sets the next alarm, or takes it back when Skibo should not run in the background. */
    fun plan(context: Context) {
        val alarms = context.getSystemService(AlarmManager::class.java)
        val alarm = PendingIntent.getBroadcast(context, 0, Intent(context, WakeReceiver::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        if (!SkiboService.reachable(context)) return alarms.cancel(alarm)
        alarms.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, SystemClock.elapsedRealtime() + EVERY, alarm)
    }
}
