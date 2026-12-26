package app.skibo.messenger

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.ClipData
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.system.OsConstants
import android.util.Log
import android.view.WindowManager
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.Inet6Address

/**
 * Everything Skibo needs from Android, on one channel ("skibo/platform"):
 * links coming in, the network changing, notifications, ringing, staying
 * reachable in the background, and the permissions those need.
 *
 * Calls into Dart wait until Dart says it is ready, so a notification action
 * that starts the process is not lost.
 */
class Platform(private val context: Context, engine: FlutterEngine) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "skibo/platform")
    private val main = Handler(Looper.getMainLooper())
    private var ready = false
    private val queue = ArrayDeque<Pair<String, Any?>>()
    private var activity: Activity? = null
    private var lock: WifiManager.MulticastLock? = null
    private var permissionReply: MethodChannel.Result? = null
    private var batteryReply: MethodChannel.Result? = null
    private val drive = Drive(context)
    private val files = Attachments(context)
    private var visible = false
    private var pickedPhoto = false
    private var voiceReply: MethodChannel.Result? = null
    private var galleryReply: MethodChannel.Result? = null
    private var audioReply: MethodChannel.Result? = null
    private val backupCache = File(context.cacheDir, "skibo-backups").apply {
        mkdirs()
        listFiles()?.forEach { it.delete() }
    }
    private val media = ChatMedia(context, engine.renderer)
    private val scanner = CodeScanner()
    /** A call brought Skibo over a locked screen. */
    private var overLock = false
    /** There are pictures to look at: the screen stays on. */
    private var bright = false
    val notes = Notes(context)
    val ringer = Ringer(context)

    init {
        channel.setMethodCallHandler(::onCall)
        watchNetwork()
    }

    /** Calls Dart now, or as soon as it is ready. */
    fun invoke(method: String, args: Any? = null) {
        main.post {
            if (ready) channel.invokeMethod(method, args) else queue.add(method to args)
        }
    }

    fun attach(a: Activity) {
        activity = a
        if (bright) keepScreenOn(a, true)
    }

    fun foreground(a: Activity) {
        if (activity === a) visible = true
    }

    fun background(a: Activity) {
        if (activity === a) {
            visible = false
            files.stopVoice(false)
        }
    }

    fun detach(a: Activity) {
        if (activity === a) activity = null
    }

    /** What the activity was opened for. */
    fun fromIntent(a: Activity, intent: Intent?) {
        if (intent == null) return
        linkFrom(intent)?.let { invoke("link", it) }
        intent.getStringExtra(Notes.EXTRA_OPEN)?.let { invoke("open", it) }
        intent.getStringExtra(Notes.EXTRA_CALL)?.let { action ->
            if (context.getSystemService(KeyguardManager::class.java).isKeyguardLocked) overLock = true
            showOverLockScreen(a, true)
            if (action == "accept") {
                ringer.stop()
                notes.cancelIncomingCall()
            }
            invoke("call", action)
        }
    }

    /** Android asks which app [what] goes to. */
    private fun share(what: Intent) {
        val chooser = Intent.createChooser(what, null)
        activity?.startActivity(chooser) ?: context.startActivity(chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun linkFrom(intent: Intent): String? = when (intent.action) {
        Intent.ACTION_VIEW -> intent.dataString
        Intent.ACTION_SEND -> intent.getStringExtra(Intent.EXTRA_TEXT)
        else -> null
    }?.takeIf { it.contains("skibo://") || it.contains("masud70.github.io/skibo/") }

    @Suppress("UNCHECKED_CAST")
    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<String, Any?> ?: emptyMap()
        when (call.method) {
            "ready" -> {
                ready = true
                while (queue.isNotEmpty()) {
                    val (m, a) = queue.removeFirst()
                    channel.invokeMethod(m, a)
                }
                result.success(null)
            }
            "multicastLock" -> result.success(multicastLock())
            "phoneState" -> result.success(phoneState())
            "awake" -> {
                WakeUp.done()
                result.success(null)
            }
            "openWifi" -> {
                // Android 10 and later let no app turn Wi-Fi off and on; this
                // panel puts the switch one tap away.
                val panel = if (Build.VERSION.SDK_INT >= 29) Intent(Settings.Panel.ACTION_WIFI) else null
                openSettings(panel ?: Intent(Settings.ACTION_WIFI_SETTINGS), Intent(Settings.ACTION_WIFI_SETTINGS))
                result.success(null)
            }
            "share" -> {
                share(Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, call.arguments as? String ?: "")
                })
                result.success(null)
            }
            "sharePicture" -> {
                val png = args["png"] as ByteArray
                val name = args["name"] as String
                Thread {
                    // One at a time: the next replaces it. The app it goes to may read this one file.
                    val uri = runCatching {
                        val file = File(File(context.cacheDir, "share").apply { mkdirs() }, name)
                        file.writeBytes(png)
                        FileProvider.getUriForFile(context, "${context.packageName}.share", file)
                    }.getOrNull()
                    main.post {
                        if (uri != null) share(Intent(Intent.ACTION_SEND).apply {
                            type = "image/png"
                            putExtra(Intent.EXTRA_STREAM, uri)
                            clipData = ClipData.newRawUri(null, uri) // for the preview, and so that it may be read
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        })
                        result.success(null)
                    }
                }.start()
            }
            "notifyMessage" -> {
                notes.message(
                    args["cid"] as String, args["name"] as String,
                    (args["texts"] as List<String>), (args["times"] as List<Number>).map { it.toLong() },
                    args["private"] == true, args["photo"] as? ByteArray, args["reply"] != false,
                )
                result.success(null)
            }
            "cancelMessages" -> {
                notes.cancelChat(call.arguments as String, missed = true)
                result.success(null)
            }
            "forget" -> {
                notes.forget(call.arguments as String)
                result.success(null)
            }
            "notifyCall" -> {
                // wake=false: Skibo was on screen and just went away. If the screen
                // went off, that was the power button, which silences a ringing phone.
                val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                val silenced = args["wake"] == false && !power.isInteractive
                notes.incomingCall(args["cid"] as String, args["name"] as String, args["video"] == true, silenced,
                    args["photo"] as? ByteArray, args["text"] as? String)
                if (silenced) ringer.stop() else ringer.ring()
                result.success(null)
            }
            "hideCall" -> {
                notes.cancelIncomingCall()
                result.success(null)
            }
            "cancelCall" -> {
                notes.cancelIncomingCall()
                ringer.stop()
                result.success(null)
            }
            "missedCall" -> {
                notes.missedCall(args["cid"] as String, args["name"] as String, args["video"] == true,
                    args["photo"] as? ByteArray)
                result.success(null)
            }
            "ring" -> {
                if (call.arguments == true) ringer.ring() else ringer.stop()
                result.success(null)
            }
            "ringback" -> {
                ringer.ringback(call.arguments == true)
                result.success(null)
            }
            "setRingtone" -> {
                ringer.choice = if (call.arguments == Ringer.PHONE) Ringer.PHONE else Ringer.SKIBO
                result.success(null)
            }
            "previewTone" -> {
                val what = call.arguments as? String
                if (what == null) ringer.stopPreview() else ringer.preview(what)
                result.success(null)
            }
            "openToneSettings" -> {
                openSettings(if (Build.VERSION.SDK_INT >= 26) {
                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, Notes.MESSAGES)
                } else {
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                })
                result.success(null)
            }
            "reachable" -> {
                SkiboService.setReachable(context, call.arguments == true)
                result.success(null)
            }
            "keepScreenOn" -> {
                bright = call.arguments == true
                activity?.let { keepScreenOn(it, bright) }
                result.success(null)
            }
            "callActive" -> {
                val active = args["active"] == true
                SkiboService.call(context, active, args["video"] == true,
                    args["name"] as? String ?: "", args["cid"] as? String ?: "")
                if (!active) activity?.let { a ->
                    showOverLockScreen(a, false)
                    // The lock screen comes back, and unlocking the phone
                    // returns to whatever was open before the call.
                    if (overLock && context.getSystemService(KeyguardManager::class.java).isKeyguardLocked) {
                        a.moveTaskToBack(true)
                    }
                    overLock = false
                }
                result.success(null)
            }
            "status" -> result.success(status())
            "jpeg" -> {
                val png = call.argument<ByteArray>("png")
                val quality = call.argument<Int>("quality") ?: 82
                Thread {
                    val bytes = try { jpeg(png, quality) } catch (_: Exception) { null }
                    main.post { result.success(bytes) }
                }.start()
            }
            "pickMedia" -> {
                if (documentReply != null) return result.success(null)
                pickedPhoto = call.arguments == "photo"
                val document = Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                when (call.arguments) {
                    "photo" -> pickDocument(REQUEST_MEDIA, result, gallery(true), document.setType("image/*"))
                    "video" -> pickDocument(REQUEST_MEDIA, result, gallery(false), document.setType("video/*"))
                    "audio" -> pickDocument(REQUEST_MEDIA, result, document.setType("audio/*"))
                    else -> pickDocument(REQUEST_MEDIA, result, document.setType("*/*"))
                }
            }
            "audioAccess" -> {
                val a = activity ?: return result.success(false)
                val need = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_AUDIO
                    else Manifest.permission.READ_EXTERNAL_STORAGE
                if (a.checkSelfPermission(need) == PackageManager.PERMISSION_GRANTED) {
                    result.success(true)
                } else {
                    audioReply?.success(false)
                    audioReply = result
                    a.requestPermissions(arrayOf(need), PERMISSION_AUDIO)
                }
            }
            "audioList" -> files.audio(result)
            "audioOpen" -> files.chosen(ContentUris.withAppendedId(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, (call.arguments as Number).toLong()), false, result)
            "openFile" -> files.view(call.arguments as String, result) { uri, type ->
                try {
                    activity?.startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, type)
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)) != null
                } catch (_: Exception) {
                    false // no app for it
                }
            }
            "discardDraft" -> {
                files.discard(call.arguments as String)
                result.success(null)
            }
            "galleryPhoto" -> files.photo(call.arguments as String, result)
            "galleryDelete" -> files.delete(args["location"] as String, (args["size"] as Number).toLong(), result)
            "galleryValid" -> files.valid(args["location"] as String, (args["size"] as Number).toLong(), result)
            "mediaReader" -> files.reader(args["handle"] as? String, args["location"] as? String, result)
            "mediaRead" -> files.read(call.arguments as String, result)
            "mediaClose" -> files.close(call.arguments as String, result)
            "galleryStart" -> files.gallery(args["kind"] as String, args["mime"] as String,
                args["name"] as String, result)
            "mediaWrite" -> files.write(args["id"] as String, args["data"] as ByteArray, result)
            "mediaFinish" -> files.finish(args["id"] as String, args["ok"] == true, result)
            "scanCode" -> scanner.start(call.arguments as String, result)
            "scanStop" -> {
                scanner.stop()
                result.success(null)
            }
            "readCode" -> scanner.read(call.arguments as ByteArray, result)
            "openAppSettings" -> {
                openAppSettings()
                result.success(null)
            }
            // Never asks: whether a ringing video call may show the camera already.
            "callAccess" -> result.success(
                listOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO).all {
                    context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
                },
            )
            "voiceAccess" -> {
                val a = activity ?: return result.success(false)
                if (a.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                    result.success(true)
                } else {
                    voiceReply?.success(false)
                    voiceReply = result
                    a.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), PERMISSION_VOICE)
                }
            }
            "galleryAccess" -> {
                val a = activity ?: return result.success(false)
                if (Build.VERSION.SDK_INT >= 29 ||
                    a.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED) {
                    result.success(true)
                } else {
                    galleryReply?.success(false)
                    galleryReply = result
                    a.requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), PERMISSION_GALLERY)
                }
            }
            "voiceStart" -> result.success(visible && activity != null && files.startVoice())
            "voiceStop" -> result.success(files.stopVoice(call.arguments == true))
            "prepareMedia" -> {
                val bytes = args["bytes"] as? ByteArray
                val uri = if (bytes != null) null else try {
                    files.source(args["handle"] as? String, args["location"] as? String)
                } catch (_: Exception) { return result.success(null) }
                media.prepare(args["session"] as Int, bytes, uri, args["video"] == true, result)
            }
            "controlMedia" -> result.success(media.control(args["session"] as Int, args["action"] as String,
                args["position"] as? Int))
            "backupCreate" -> pickDocument(REQUEST_BACKUP_CREATE, result, Intent(Intent.ACTION_CREATE_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("application/octet-stream")
                .putExtra(Intent.EXTRA_TITLE, "Skibo backup.skibo"))
                // Not EXTRA_INITIAL_URI to open on a memory card: on Xiaomi, Save then does nothing.
            "backupDiscard" -> {
                // A file just made on this phone, which is not a backup place: take it away again.
                val uri = Uri.parse(call.arguments as String)
                Thread {
                    try {
                        DocumentsContract.deleteDocument(context.contentResolver, uri)
                    } catch (_: Exception) {
                    }
                    forget(uri)
                    main.post { result.success(null) }
                }.start()
            }
            "hasMemoryCard" -> result.success(hasMemoryCard())
            "backupConnect" -> pickDocument(REQUEST_BACKUP_CONNECT, result, Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                .setType("*/*"))
            "backupOpen" -> pickDocument(REQUEST_BACKUP_OPEN, result, Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*"))
            "backupRead" -> backupRead(Uri.parse(call.arguments as String), result)
            "backupPlan" -> {
                BackupJob.plan(context, (args["card"] as? Number)?.toLong(),
                    (args["cloud"] as? Number)?.toLong(), args["wifi"] == true)
                result.success(null)
            }
            "backupFinished" -> {
                BackupJob.finish(call.arguments as Int)
                result.success(null)
            }
            "backupStage" -> result.success(File.createTempFile("send-", ".skibo", backupCache).path)
            "backupWrite" -> backupWrite(Uri.parse(args["uri"] as String), args["data"] as? ByteArray,
                args["path"] as? String, result)
            "backupForget" -> {
                forget(Uri.parse(call.arguments as String))
                result.success(null)
            }
            "driveToken" -> drive.token(activity, args["account"] as? String, args["bad"] as? String,
                args["ask"] == true, args["backup"] == true, args["both"] == true) { result.success(it) }
            "driveRevoke" -> drive.revoke(call.arguments as String) { result.success(null) }
            "requestNotifications" -> requestNotifications(result)
            "requestBattery" -> requestBattery(result)
            "openNotificationSettings" -> {
                openSettings(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
                result.success(null)
            }
            "openFullScreenSettings" -> {
                if (Build.VERSION.SDK_INT >= 34) {
                    openSettings(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                        Uri.parse("package:${context.packageName}")))
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** What the settings screen shows: each thing Skibo needs to reach you. */
    private fun status(): Map<String, Any> {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        return mapOf(
            "notifications" to nm.areNotificationsEnabled(),
            "battery" to Background.allowed(context),
            "restricted" to Background.restricted(context),
            "fullScreen" to fullScreenAllowed(nm),
            "reachable" to SkiboService.reachable(context),
        )
    }

    private fun fullScreenAllowed(nm: NotificationManager): Boolean =
        if (Build.VERSION.SDK_INT >= 34) nm.canUseFullScreenIntent() else true

    private fun requestNotifications(result: MethodChannel.Result) {
        val a = activity
        if (Build.VERSION.SDK_INT < 33 || a == null ||
            a.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            result.success(status()["notifications"])
            return
        }
        permissionReply?.success(false)
        permissionReply = result
        a.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), PERMISSION_NOTIFICATIONS)
    }

    fun onPermissionResult(code: Int, results: IntArray) {
        val ok = results.firstOrNull() == PackageManager.PERMISSION_GRANTED
        if (code == PERMISSION_VOICE) {
            voiceReply?.success(ok)
            voiceReply = null
            return
        }
        if (code == PERMISSION_GALLERY) {
            galleryReply?.success(ok)
            galleryReply = null
            return
        }
        if (code == PERMISSION_AUDIO) {
            audioReply?.success(ok)
            audioReply = null
            return
        }
        if (code != PERMISSION_NOTIFICATIONS) return
        permissionReply?.success(results.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        permissionReply = null
    }

    /** A picture Flutter drew (PNG) as a small JPEG, for sending phone to phone. */
    private fun jpeg(png: ByteArray?, quality: Int): ByteArray? {
        val bitmap = png?.let { BitmapFactory.decodeByteArray(it, 0, it.size) } ?: return null
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(30, 95), out)
        bitmap.recycle()
        return out.toByteArray()
    }

    /**
     * Android's "always run in the background?" question. Answers with the
     * setting once that screen closes, so Skibo never shows a stale state.
     * "Restricted" can't be asked about: that is changed on Android's page
     * about Skibo, under Battery.
     */
    private fun requestBattery(result: MethodChannel.Result) {
        val a = activity
        if (Background.unoptimized(context)) {
            val restricted = Background.restricted(context)
            if (restricted) openAppSettings()
            result.success(!restricted)
            return
        }
        val ask = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:${context.packageName}"))
        if (a == null) {
            openSettings(ask)
            result.success(false)
            return
        }
        batteryReply?.success(false)
        batteryReply = result
        // On Xiaomi phones two other apps claim this question as well, and
        // Android would let the user choose between them. Only the one of
        // Android's settings asks it.
        for (question in listOf(Intent(ask).setPackage("com.android.settings"), ask)) {
            try {
                @Suppress("DEPRECATION")
                a.startActivityForResult(question, REQUEST_BATTERY)
                return
            } catch (_: Exception) {
                // Not on this phone.
            }
        }
        batteryReply = null
        openSettings(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        result.success(false)
    }

    fun onActivityResult(code: Int, ok: Boolean, data: Intent?) {
        when (code) {
            Drive.REQUEST -> drive.onResult(data)
            REQUEST_BATTERY -> {
                if (Background.unoptimized(context) && Background.restricted(context)) openAppSettings()
                Background.check(context)
                batteryReply?.success(Background.allowed(context))
                batteryReply = null
            }
            REQUEST_MEDIA -> {
                val reply = documentReply.also { documentReply = null } ?: return
                val uri = data?.data
                if (!ok || uri == null) return reply.success(null)
                files.chosen(uri, pickedPhoto, reply)
            }
            REQUEST_BACKUP_CREATE, REQUEST_BACKUP_CONNECT -> {
                val reply = documentReply.also { documentReply = null } ?: return
                val uri = data?.data
                if (!ok || uri == null) return reply.success(null)
                try {
                    context.contentResolver.takePersistableUriPermission(uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                } catch (_: Exception) {
                    // Some apps grant only for now: then the daily backup will say so.
                }
                reply.success(mapOf("uri" to uri.toString(), "place" to placeOf(uri), "kind" to kindOf(uri)))
            }
            REQUEST_BACKUP_OPEN -> {
                val reply = documentReply.also { documentReply = null } ?: return
                val uri = data?.data
                if (!ok || uri == null) return reply.success(null)
                backupRead(uri, reply, picking = true)
            }
        }
    }

    private var documentReply: MethodChannel.Result? = null

    /**
     * The gallery, to choose one photo or video: Android's own picker, which
     * shows Skibo only what is chosen. Phones without it have a gallery app,
     * whose answer Skibo can read if it may read the storage (Android 9 and
     * older). Null when there is neither.
     */
    private fun gallery(photo: Boolean): Intent? {
        if (PickVisualMedia.isPhotoPickerAvailable(context)) {
            val type = if (photo) PickVisualMedia.ImageOnly else PickVisualMedia.VideoOnly
            return PickVisualMedia().createIntent(context, PickVisualMediaRequest.Builder().setMediaType(type).build())
        }
        if (Build.VERSION.SDK_INT < 29 &&
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
            return null
        }
        return Intent(Intent.ACTION_PICK).setDataAndType(
            if (photo) MediaStore.Images.Media.EXTERNAL_CONTENT_URI else MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            if (photo) "image/*" else "video/*")
    }

    /**
     * Opens the first of [screens] that this phone has, such as Android's own
     * "save to" or "open" screen, where any app that keeps files can be chosen.
     */
    private fun pickDocument(code: Int, result: MethodChannel.Result, vararg screens: Intent?) {
        val a = activity ?: return result.success(null)
        if (documentReply != null) return result.success(null)
        documentReply = result
        for (screen in screens) {
            try {
                @Suppress("DEPRECATION")
                a.startActivityForResult(screen ?: continue, code)
                return
            } catch (_: Exception) {
                // Not on this phone: the next one.
            }
        }
        documentReply = null
        result.success(null)
    }

    /** Stage the encrypted document before any replacement is attempted. */
    private fun backupRead(uri: Uri, result: MethodChannel.Result, picking: Boolean = false) {
        Thread {
            try {
                val target = File.createTempFile("restore-", ".skibo", backupCache)
                try {
                    requireNotNull(context.contentResolver.openInputStream(uri)).use { input ->
                        target.outputStream().use { output -> input.copyTo(output, 256 * 1024) }
                    }
                } catch (e: Exception) {
                    target.delete()
                    throw e
                }
                main.post { result.success(target.path) }
            } catch (e: Exception) {
                val error = if (e is SecurityException || !stillThere(uri)) "gone" else "failed"
                main.post {
                    if (picking) result.success(null)
                    else result.error(error, "Could not read backup", null)
                }
            }
        }.start()
    }

    /** Replaces the backup file. Null when written, else why not: "gone" (no longer allowed, or deleted) or "failed". */
    private fun backupWrite(uri: Uri, data: ByteArray?, path: String?, result: MethodChannel.Result) {
        Thread {
            val error = writeDocument(uri, data, path)
            main.post { result.success(error) }
        }.start()
    }

    /**
     * Apps that keep files differ in how a file may be replaced. On the phone,
     * "wt" (write, cut to the new length) is needed, as plain "w" may leave the
     * old file's tail behind. Google Drive and other cloud apps refuse "wt",
     * often with FileNotFoundException, but take "w", which on them replaces
     * the whole file. So each is tried in turn, and only when both fail does
     * Skibo look whether the file is still there, to tell "gone" from "failed".
     */
    private fun writeDocument(uri: Uri, data: ByteArray?, path: String?): String? {
        val file = path?.let { File(it) }
        if (file == null && (data == null || data.size > MAX_BACKUP)) return "failed"
        if (file != null && (file.canonicalFile.parentFile != backupCache.canonicalFile || !file.isFile)) return "failed"
        for (mode in arrayOf("wt", "w")) {
            try {
                val out = context.contentResolver.openOutputStream(uri, mode) ?: continue
                out.use { output ->
                    if (file == null) output.write(requireNotNull(data))
                    else file.inputStream().use { it.copyTo(output, 256 * 1024) }
                }
                return null
            } catch (e: SecurityException) {
                Log.w(TAG, "Backup: no longer allowed to write (${e.javaClass.simpleName})")
                return "gone"
            } catch (e: Exception) {
                Log.w(TAG, "Backup: writing with \"$mode\" failed (${e.javaClass.simpleName}: ${e.message?.take(120)})")
            }
        }
        return if (stillThere(uri)) "failed" else "gone"
    }

    /** Whether the backup file can still be seen. Unsure (say, no network) counts as there. */
    private fun stillThere(uri: Uri): Boolean = try {
        context.contentResolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID), null, null, null)
            ?.use { it.moveToFirst() } ?: false
    } catch (_: SecurityException) {
        false
    } catch (_: IllegalArgumentException) {
        false
    } catch (_: java.io.FileNotFoundException) {
        false
    } catch (_: Exception) {
        true
    }

    private fun forget(uri: Uri) {
        try {
            context.contentResolver.releasePersistableUriPermission(uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        } catch (_: Exception) {
        }
    }

    /**
     * Where a chosen file is: "phone" (the phone's own storage, where Skibo
     * already keeps everything, so not a backup), "card" (a memory card or
     * USB drive) or "other" (Google Drive and other apps that keep files).
     */
    private fun kindOf(uri: Uri): String = when (uri.authority) {
        "com.android.externalstorage.documents" ->
            if (DocumentsContract.getDocumentId(uri).startsWith("primary:")) "phone" else "card"
        "com.android.providers.downloads.documents", "com.android.providers.media.documents" -> "phone"
        else -> "other"
    }

    /** A memory card is in the phone, ready to use. */
    private fun hasMemoryCard(): Boolean = try {
        context.getSystemService(android.os.storage.StorageManager::class.java).storageVolumes
            .any { it.isRemovable && it.state == android.os.Environment.MEDIA_MOUNTED }
    } catch (_: Exception) {
        false
    }

    /** What to call the place a backup goes, in words people know. */
    private fun placeOf(uri: Uri): String = when (uri.authority) {
        "com.google.android.apps.docs.storage", "com.google.android.apps.docs.storage.legacy" -> "Google Drive"
        "com.microsoft.skydrive.content.StorageAccessProvider" -> "OneDrive"
        "com.dropbox.product.android.dbapp.document_provider.documents" -> "Dropbox"
        "com.android.providers.downloads.documents" -> "Downloads"
        "com.android.externalstorage.documents" ->
            if (DocumentsContract.getDocumentId(uri).startsWith("primary:")) "This phone" else "Memory card"
        else -> try {
            val pm = context.packageManager
            uri.authority?.let { pm.resolveContentProvider(it, 0)?.loadLabel(pm)?.toString() } ?: "Another app"
        } catch (_: Exception) {
            "Another app"
        }
    }

    /** Android's page about Skibo. */
    private fun openAppSettings() = openSettings(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        Uri.parse("package:${context.packageName}")))

    private fun openSettings(intent: Intent, fallback: Intent? = null) {
        try {
            val a = activity
            if (a != null) a.startActivity(intent)
            else context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: Exception) {
            try {
                context.startActivity((fallback ?: Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${context.packageName}"))).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (_: Exception) {
            }
        }
    }

    /**
     * What connections to other phones depend on: the network in use, and the
     * battery (a phone running low passes nothing on for others).
     *
     * "v6" says whether this network carries IPv6 out to the internet: "ok",
     * "none" (it has no IPv6 at all), or "lost": the phone holds global IPv6
     * addresses but no IPv6 default route. Android does that on Wi-Fi after
     * the router misses a reachability check ("loss of IPv6 default router")
     * and keeps it that way until Wi-Fi reconnects.
     *
     * "stable" are the IPv6 addresses that stay for days. Android also makes
     * temporary ones, a new one every day, which are no good for a note that
     * says where this phone is.
     */
    private fun phoneState(): Map<String, Any?> {
        val battery = context.getSystemService(BatteryManager::class.java)
        val state = mutableMapOf<String, Any?>(
            "v6" to "unknown",
            "wifi" to false,
            "connected" to false,
            "battery" to (battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY).takeIf { it in 0..100 } ?: 100),
            "charging" to battery.isCharging,
        )
        val cm = context.getSystemService(ConnectivityManager::class.java)
        val net = cm?.activeNetwork
        val lp = net?.let { cm.getLinkProperties(it) }
        val caps = net?.let { cm.getNetworkCapabilities(it) }
        if (lp == null || caps == null) return state
        val global = lp.linkAddresses.filter {
            val a = it.address
            a is Inet6Address && (a.address[0].toInt() and 0xE0) == 0x20
        }
        val passing = OsConstants.IFA_F_TEMPORARY or OsConstants.IFA_F_DEPRECATED or OsConstants.IFA_F_TENTATIVE
        val route = lp.routes.any { it.isDefaultRoute && it.destination.address is Inet6Address }
        state["v6"] = when {
            route -> "ok"
            global.isNotEmpty() -> "lost"
            else -> "none"
        }
        state["connected"] = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        state["wifi"] = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        // A VPN's own addresses are of no use to anyone else.
        if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) state["interface"] = lp.interfaceName
        state["stable"] = global.filter { it.flags and passing == 0 }.mapNotNull { it.address.hostAddress }
        return state
    }

    private fun keepScreenOn(a: Activity, on: Boolean) {
        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
        if (on) a.window.addFlags(flag) else a.window.clearFlags(flag)
    }

    /** A call may be answered from the lock screen, and only then. */
    private fun showOverLockScreen(a: Activity, on: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            a.setShowWhenLocked(on)
            a.setTurnScreenOn(on)
        }
    }

    /** Android drops Wi-Fi multicast unless an app holds this lock; Skibo
     *  needs it to find other Skibo phones on the same network. */
    private fun multicastLock(): Boolean = try {
        if (lock == null) {
            val wifi = context.getSystemService(Context.WIFI_SERVICE) as WifiManager
            lock = wifi.createMulticastLock("skibo").apply {
                setReferenceCounted(false)
                acquire()
            }
        }
        true
    } catch (_: Exception) {
        false
    }

    /** The default network can keep its ID while acquiring new addresses or
     *  routes. Ignore unrelated changes such as DNS and signal strength. */
    private fun watchNetwork() {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        fun routeOf(p: LinkProperties) = Triple(
            p.interfaceName, p.linkAddresses.map { it.address to it.prefixLength }.toSet(), p.routes.toSet()
        )
        try {
            cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                // Skip an initial replay of the current network, but handle
                // the first network after Skibo was started offline.
                private var current = cm.activeNetwork
                private var route = current?.let { cm.getLinkProperties(it) }?.let(::routeOf)
                private var blocked = false

                override fun onAvailable(network: Network) {
                    if (network == current) return
                    current = network
                    usable = false
                    route = null
                    blocked = false
                    invoke("network")
                }

                override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                    if (network != current) return
                    val next = routeOf(linkProperties)
                    if (next != route) invoke("network")
                    route = next
                }

                private var usable = false
                override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                    if (network != current) return
                    val connected = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                    if (connected && !usable) invoke("backupDue", 0)
                    usable = connected
                }

                override fun onBlockedStatusChanged(network: Network, isBlocked: Boolean) {
                    if (network != current) return
                    if (blocked && !isBlocked) invoke("network")
                    blocked = isBlocked
                }

                override fun onLost(network: Network) {
                    if (network == current) {
                        current = null
                        route = null
                        invoke("network")
                    }
                }
            })
        } catch (_: Exception) {
        }

        // A cellular address may appear while a Wi-Fi chat is still open.
        // Share it over that link before the handover. This passive callback
        // never requests mobile data or binds traffic to a particular SIM.
        try {
            val mobile = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            cm.registerNetworkCallback(mobile, object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) = invoke("addresses")
                override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) =
                    invoke("addresses")
                override fun onLost(network: Network) = invoke("addresses")
            })
        } catch (_: Exception) {
        }
    }

    companion object {
        private const val PERMISSION_NOTIFICATIONS = 7301
        private const val REQUEST_BATTERY = 7302
        private const val REQUEST_BACKUP_CREATE = 7303
        private const val REQUEST_BACKUP_OPEN = 7304
        private const val REQUEST_BACKUP_CONNECT = 7311
        // Drive.REQUEST owns 7305. Never route a picker result to OAuth.
        private const val REQUEST_MEDIA = 7306
        private const val PERMISSION_VOICE = 7307
        private const val PERMISSION_GALLERY = 7309
        private const val PERMISSION_AUDIO = 7310
        private const val MAX_BACKUP = 256 * 1024 * 1024
        private const val TAG = "Skibo"
    }
}
