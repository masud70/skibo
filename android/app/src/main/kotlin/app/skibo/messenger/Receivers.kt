package app.skibo.messenger

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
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
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED ->
                // Creating the application already started the engine; keep the process.
                SkiboService.refresh(context)
        }
    }
}
