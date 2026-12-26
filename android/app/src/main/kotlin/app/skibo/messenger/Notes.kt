package app.skibo.messenger

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.Rect
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.app.RemoteInput
import androidx.core.content.LocusIdCompat
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat

/**
 * Skibo's notifications. Everything shown here was produced on this phone:
 * there is no push server, so a notification only appears while Skibo runs.
 */
class Notes(private val context: Context) {
    private val nm = NotificationManagerCompat.from(context)

    /** Skibo's "Chirp", the sound of new messages and missed calls. */
    // By name, not by number: a channel keeps its sound for good, and resource
    // numbers can change from one build to the next.
    private val tone: Uri = Uri.parse("android.resource://${context.packageName}/raw/skibo_note")

    init {
        if (Build.VERSION.SDK_INT >= 26) {
            val system = context.getSystemService(NotificationManager::class.java)
            val sound = { usage: Int ->
                AudioAttributes.Builder().setUsage(usage).setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
            }
            // The channels of the first test builds had Android's default sound;
            // a channel's sound cannot change, so those are replaced.
            for (old in listOf("messages", "missed", "chat_messages", "missed_calls")) {
                system.deleteNotificationChannel(old)
            }
            system.createNotificationChannels(listOf(
                NotificationChannel(MESSAGES, "Messages", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "New messages from your contacts"
                    setSound(tone, sound(AudioAttributes.USAGE_NOTIFICATION_COMMUNICATION_INSTANT))
                },
                NotificationChannel(CALLS, "Incoming calls", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Rings when a contact calls you"
                    setSound(null, null) // Skibo plays the ringtone itself, for as long as it rings.
                    enableVibration(false)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                },
                NotificationChannel(MISSED, "Missed calls", NotificationManager.IMPORTANCE_DEFAULT).apply {
                    setSound(tone, sound(AudioAttributes.USAGE_NOTIFICATION))
                },
                NotificationChannel(ONGOING, "Ongoing call", NotificationManager.IMPORTANCE_LOW).apply {
                    setSound(null, null)
                },
                NotificationChannel(BACKGROUND, "Running in the background", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Tells you when Android stops Skibo from receiving messages and calls"
                    setSound(tone, sound(AudioAttributes.USAGE_NOTIFICATION))
                },
            ))
        }
    }

    /** Profile photos of contacts seen lately, for notifications posted from Android's side. */
    private val photos = HashMap<String, ByteArray>()

    private fun photoOf(cid: String, photo: ByteArray?): ByteArray? {
        if (photo != null) photos[cid] = photo
        return photo ?: photos[cid]
    }

    private fun open(extra: String, value: String, code: Int): PendingIntent =
        PendingIntent.getActivity(context, code,
            Intent(context, MainActivity::class.java).putExtra(extra, value)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

    private fun broadcast(action: String, cid: String?, code: Int, mutable: Boolean = false): PendingIntent =
        PendingIntent.getBroadcast(context, code,
            Intent(context, NotificationReceiver::class.java).setAction(action).putExtra(EXTRA_CID, cid),
            PendingIntent.FLAG_UPDATE_CURRENT or
                (if (mutable) PendingIntent.FLAG_MUTABLE else PendingIntent.FLAG_IMMUTABLE))

    private fun person(name: String, key: String, photo: ByteArray? = null) = Person.Builder()
        .setName(name).setKey(key).setIcon(IconCompat.createWithBitmap(avatar(name, key, photo))).build()

    /** The unread messages of one chat, newest last. */
    fun message(cid: String, name: String, texts: List<String>, times: List<Long>, private: Boolean,
                photo: ByteArray? = null, canReply: Boolean = true) {
        val code = cid.hashCode()
        val picture = photoOf(cid, photo)
        val them = person(name, cid, picture)
        val style = NotificationCompat.MessagingStyle(Person.Builder().setName("You").build())
        texts.forEachIndexed { i, t ->
            style.addMessage(if (private) "New message" else t, times.getOrElse(i) { System.currentTimeMillis() }, them)
        }
        val reply = NotificationCompat.Action.Builder(0, "Reply", broadcast(ACTION_REPLY, cid, code, mutable = true))
            .addRemoteInput(RemoteInput.Builder(KEY_REPLY).setLabel("Message $name").build())
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_REPLY)
            .setShowsUserInterface(false)
            .build()
        conversation(cid, name, them, picture)
        val read = NotificationCompat.Action.Builder(0, "Mark as read", broadcast(ACTION_READ, cid, code))
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_MARK_AS_READ)
            .setShowsUserInterface(false)
            .build()
        post(TAG_CHAT, code, NotificationCompat.Builder(context, MESSAGES)
            .setSmallIcon(R.drawable.ic_stat_skibo)
            .setColor(BRAND)
            .setStyle(style)
            .setShortcutId(cid)
            .setLocusId(LocusIdCompat(cid))
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setSound(tone) // Android 7 has no channels
            .setContentIntent(open(EXTRA_OPEN, cid, code))
            .setDeleteIntent(onDismiss(TAG_CHAT, cid))
            .setAutoCancel(true)
            .setGroup(GROUP_INBOX)
            .apply { if (canReply) addAction(reply) }
            .addAction(read)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(NotificationCompat.Builder(context, MESSAGES)
                .setSmallIcon(R.drawable.ic_stat_skibo).setColor(BRAND)
                .setContentTitle("Skibo").setContentText("New message").build())
            .build())
        syncInbox(added = TAG_CHAT to code)
    }

    /**
     * A conversation shortcut for the chat. With it, Android treats the
     * notification as a conversation: the contact's picture, the conversations
     * section, priority if the user wants it. Long-pressing the app icon also
     * lists recent chats.
     */
    private fun conversation(cid: String, name: String, them: Person, photo: ByteArray?) {
        try {
            ShortcutManagerCompat.pushDynamicShortcut(context, ShortcutInfoCompat.Builder(context, cid)
                .setShortLabel(name)
                .setLongLived(true)
                .setPerson(them)
                .setLocusId(LocusIdCompat(cid))
                .setIcon(IconCompat.createWithAdaptiveBitmap(avatar(name, cid, photo, adaptive = true)))
                .setIntent(Intent(context, MainActivity::class.java)
                    .setAction(Intent.ACTION_VIEW).putExtra(EXTRA_OPEN, cid))
                .build())
        } catch (_: RuntimeException) {
            // The notification works without it, as a plain one.
        }
    }

    /** A deleted contact: nothing of theirs stays on screen. */
    fun forget(cid: String) {
        try {
            ShortcutManagerCompat.removeLongLivedShortcuts(context, listOf(cid))
        } catch (_: RuntimeException) {
        }
        cancelChat(cid, missed = true)
    }

    /** Clears a chat's message notification, and its missed calls when [missed]. */
    fun cancelChat(cid: String, missed: Boolean = false) {
        val gone = mutableSetOf(TAG_CHAT to cid.hashCode())
        if (missed) gone += TAG_MISSED to cid.hashCode()
        for ((tag, id) in gone) nm.cancel(tag, id)
        syncInbox(gone = gone)
    }

    /** The user swiped a notification of the bundle away. */
    fun dismissed(tag: String, cid: String) = syncInbox(gone = setOf(tag to cid.hashCode()))

    private fun onDismiss(tag: String, cid: String): PendingIntent =
        PendingIntent.getBroadcast(context, cid.hashCode(),
            Intent(context, NotificationReceiver::class.java).setAction(ACTION_DISMISSED)
                .putExtra(EXTRA_CID, cid).putExtra(EXTRA_TAG, tag)
                .setData(android.net.Uri.parse("skibo-note://$tag/${android.net.Uri.encode(cid)}")),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

    /**
     * Messages and missed calls travel as one bundle with a summary of its own.
     * Left to itself, Android bundles everything Skibo shows, and a bundle that
     * holds the ongoing status notification cannot be swiped away. Android
     * updates its list of notifications a moment after a change, so [gone] and
     * [added] say what just changed.
     */
    private fun syncInbox(gone: Set<Pair<String, Int>> = emptySet(), added: Pair<String, Int>? = null) {
        val active = try {
            context.getSystemService(NotificationManager::class.java).activeNotifications
        } catch (_: RuntimeException) {
            return
        }
        val keys = active.filter { it.notification.group == GROUP_INBOX && it.tag != TAG_INBOX }
            .mapTo(mutableSetOf()) { (it.tag ?: "") to it.id }
        keys -= gone
        added?.let { keys += it }
        if (keys.isEmpty()) {
            nm.cancel(TAG_INBOX, ID_INBOX)
            return
        }
        fun count(n: Int, one: String, many: String) = if (n == 1) "1 $one" else "$n $many"
        val chats = keys.count { it.first == TAG_CHAT }
        val missed = keys.count { it.first == TAG_MISSED }
        val text = listOfNotNull(
            if (chats > 0) count(chats, "chat", "chats") else null,
            if (missed > 0) count(missed, "missed call", "missed calls") else null,
        ).joinToString(" · ")
        post(TAG_INBOX, ID_INBOX, NotificationCompat.Builder(context, MESSAGES)
            .setSmallIcon(R.drawable.ic_stat_skibo)
            .setColor(BRAND)
            .setContentTitle("Skibo")
            .setContentText(text)
            .setGroup(GROUP_INBOX)
            .setGroupSummary(true)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setOnlyAlertOnce(true)
            .setAutoCancel(true)
            .setContentIntent(open(EXTRA_OPEN, "", 8))
            .build())
    }

    /**
     * Rings on the lock screen too: the full-screen intent opens Skibo's call
     * screen. [silenced]: the power button was pressed while it rang, so it
     * waits quietly on the lock screen instead of turning the screen back on.
     */
    fun incomingCall(cid: String, name: String, video: Boolean, silenced: Boolean = false, photo: ByteArray? = null,
                     text: String? = null) {
        val picture = photoOf(cid, photo)
        val answer = open(EXTRA_CALL, "accept", 2)
        val decline = broadcast(ACTION_DECLINE, cid, 3)
        val b = NotificationCompat.Builder(context, CALLS)
            .setSmallIcon(R.drawable.ic_stat_skibo)
            .setColor(BRAND)
            .setContentTitle(name)
            .setContentText(text ?: if (video) "Incoming video call" else "Incoming voice call")
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(true)
            .setAutoCancel(false)
            .setTimeoutAfter(60_000)
            .setGroup(GROUP_CALL)
            .setContentIntent(open(EXTRA_CALL, "show", 1))
        if (silenced) {
            // Android allows the call style only with a full-screen intent.
            b.setLargeIcon(avatar(name, cid, picture))
                .addAction(NotificationCompat.Action.Builder(0, "Decline", decline).build())
                .addAction(NotificationCompat.Action.Builder(0, "Answer", answer).build())
        } else {
            b.setFullScreenIntent(open(EXTRA_CALL, "show", 4), true)
                .setStyle(NotificationCompat.CallStyle.forIncomingCall(person(name, cid, picture), decline, answer)
                    .setIsVideo(video))
        }
        post(TAG_CALL, ID_CALL, b.build())
    }

    fun cancelIncomingCall() = nm.cancel(TAG_CALL, ID_CALL)

    fun missedCall(cid: String, name: String, video: Boolean, photo: ByteArray? = null) {
        val id = cid.hashCode()
        post(TAG_MISSED, id, NotificationCompat.Builder(context, MISSED)
            .setSmallIcon(R.drawable.ic_stat_skibo)
            .setColor(BRAND)
            .setLargeIcon(avatar(name, cid, photoOf(cid, photo)))
            .setContentTitle(if (video) "Missed video call" else "Missed voice call")
            .setContentText(name)
            .setCategory(NotificationCompat.CATEGORY_MISSED_CALL)
            .setSound(tone)
            .setContentIntent(open(EXTRA_OPEN, cid, id + 1))
            .setDeleteIntent(onDismiss(TAG_MISSED, cid))
            .setAutoCancel(true)
            .setGroup(GROUP_INBOX)
            .build())
        syncInbox(added = TAG_MISSED to id)
    }

    /** Shown by [SkiboService] during a call, with a way back and a way out. */
    fun ongoingCall(cid: String, name: String, video: Boolean): Notification =
        NotificationCompat.Builder(context, ONGOING)
            .setSmallIcon(R.drawable.ic_stat_skibo)
            .setColor(BRAND)
            .setContentTitle(name)
            .setContentText(if (video) "Video call" else "Voice call")
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setUsesChronometer(true)
            .setGroup(GROUP_SERVICE)
            .setContentIntent(open(EXTRA_CALL, "show", 5))
            .setStyle(NotificationCompat.CallStyle.forOngoingCall(
                person(name, cid, photos[cid]), broadcast(ACTION_HANGUP, null, 6)).setIsVideo(video))
            .build()

    /**
     * Android no longer lets Skibo run in the background. Stays until it does
     * again. False if notifications are off, so nobody was told.
     */
    fun backgroundOff(silent: Boolean): Boolean {
        if (!nm.areNotificationsEnabled()) return false
        val shown = try {
            context.getSystemService(NotificationManager::class.java).activeNotifications.any { it.tag == TAG_BACKGROUND }
        } catch (_: RuntimeException) {
            false
        }
        if (shown) return true
        val text = "Messages and calls can’t reach you. Tap to allow it again."
        post(TAG_BACKGROUND, ID_BACKGROUND, NotificationCompat.Builder(context, BACKGROUND)
            .setSmallIcon(R.drawable.ic_stat_skibo)
            .setColor(BRAND)
            .setContentTitle("Skibo can’t run in the background")
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setCategory(NotificationCompat.CATEGORY_ERROR)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setSound(tone)
            .setSilent(silent)
            .setOngoing(true)
            .setGroup(GROUP_SERVICE)
            .setContentIntent(open(EXTRA_OPEN, "", 9))
            .build())
        return true
    }

    fun cancelBackgroundOff() = nm.cancel(TAG_BACKGROUND, ID_BACKGROUND)

    private fun post(tag: String, id: Int, n: Notification) {
        try {
            nm.notify(tag, id, n)
        } catch (_: SecurityException) {
            // Notifications are off for Skibo; the settings screen says so.
        }
    }

    /**
     * The contact's photo, or the same initials-on-colour avatar the app
     * shows. [adaptive]: a full square for Android to cut into the launcher's
     * icon shape, with the initials inside its safe zone.
     */
    private fun avatar(name: String, key: String, photo: ByteArray? = null, adaptive: Boolean = false): Bitmap {
        val size = if (adaptive) 216 else 96
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        val picture = photo?.let { BitmapFactory.decodeByteArray(it, 0, it.size) }
        if (picture != null) {
            // The middle square of the photo, filling the icon.
            val side = minOf(picture.width, picture.height)
            val src = Rect((picture.width - side) / 2, (picture.height - side) / 2,
                (picture.width + side) / 2, (picture.height + side) / 2)
            val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
            if (!adaptive) {
                c.drawCircle(size / 2f, size / 2f, size / 2f, paint)
                paint.xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC_IN)
            }
            c.drawBitmap(picture, src, Rect(0, 0, size, size), paint)
            picture.recycle()
            return bmp
        }
        val palette = intArrayOf(0xFF0E7C6B.toInt(), 0xFFC8475B.toInt(), 0xFFB7701A.toInt(), 0xFF4A5DC4.toInt(),
            0xFF8A4FB8.toInt(), 0xFF1B7AB0.toInt(), 0xFF5F7F22.toInt(), 0xFFB0487F.toInt())
        var h = 0
        for (ch in key) h = (h * 31 + ch.code) and 0xffff
        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = palette[h % palette.size] }
        if (adaptive) c.drawColor(fill.color) else c.drawCircle(size / 2f, size / 2f, size / 2f, fill)
        val words = name.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }
        val initials = if (words.isEmpty()) "?"
            else words.take(2).joinToString("") { it.substring(0, it.offsetByCodePoints(0, 1)).uppercase() }
        val p = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = size * (if (adaptive) 0.25f else 0.38f)
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
        }
        c.drawText(initials, size / 2f, size / 2f - (p.descent() + p.ascent()) / 2, p)
        return bmp
    }

    companion object {
        const val MESSAGES = "skibo_messages"
        const val CALLS = "calls"
        const val MISSED = "skibo_missed"
        const val ONGOING = "ongoing_call"
        const val BACKGROUND = "background_off"
        const val EXTRA_OPEN = "skibo.open"
        const val EXTRA_CALL = "skibo.call"
        const val EXTRA_CID = "skibo.cid"
        const val EXTRA_TAG = "skibo.tag"
        const val KEY_REPLY = "skibo.reply"
        const val ACTION_REPLY = "app.skibo.messenger.REPLY"
        const val ACTION_READ = "app.skibo.messenger.READ"
        const val ACTION_DECLINE = "app.skibo.messenger.DECLINE"
        const val ACTION_HANGUP = "app.skibo.messenger.HANGUP"
        const val ACTION_DISMISSED = "app.skibo.messenger.DISMISSED"
        const val TAG_CHAT = "chat"
        const val TAG_CALL = "call"
        const val TAG_MISSED = "missed"
        const val TAG_INBOX = "inbox"
        const val TAG_BACKGROUND = "background"
        const val ID_CALL = 1
        const val ID_STATUS = 2
        const val ID_INBOX = 3
        const val ID_BACKGROUND = 4
        const val GROUP_INBOX = "skibo.inbox"
        const val GROUP_CALL = "skibo.call"
        const val GROUP_SERVICE = "skibo.service"
        val BRAND = 0xFF3FA9E8.toInt() // the sky of the logo, deep enough to read on a light shade
    }
}
