package app.skibo.messenger

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream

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
    /** A call brought Skibo over a locked screen. */
    private var overLock = false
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

    private fun linkFrom(intent: Intent): String? = when (intent.action) {
        Intent.ACTION_VIEW -> intent.dataString
        Intent.ACTION_SEND -> intent.getStringExtra(Intent.EXTRA_TEXT)
        else -> null
    }?.takeIf { it.contains("skibo://") }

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
            "share" -> {
                val send = Intent(Intent.ACTION_SEND).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_TEXT, call.arguments as? String ?: "")
                }
                val chooser = Intent.createChooser(send, null)
                val a = activity
                if (a != null) a.startActivity(chooser)
                else context.startActivity(chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                result.success(null)
            }
            "notifyMessage" -> {
                notes.message(
                    args["cid"] as String, args["name"] as String,
                    (args["texts"] as List<String>), (args["times"] as List<Number>).map { it.toLong() },
                    args["private"] == true, args["photo"] as? ByteArray,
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
                    args["photo"] as? ByteArray)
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
            "reachable" -> {
                SkiboService.setReachable(context, call.arguments == true)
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
            "jpeg" -> result.success(jpeg(call.argument<ByteArray>("png"), call.argument<Int>("quality") ?: 82))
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
        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        return mapOf(
            "notifications" to nm.areNotificationsEnabled(),
            "battery" to pm.isIgnoringBatteryOptimizations(context.packageName),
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
     */
    private fun requestBattery(result: MethodChannel.Result) {
        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        val a = activity
        if (pm.isIgnoringBatteryOptimizations(context.packageName)) {
            result.success(true)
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
        try {
            @Suppress("DEPRECATION")
            a.startActivityForResult(ask, REQUEST_BATTERY)
        } catch (_: Exception) {
            batteryReply = null
            openSettings(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            result.success(false)
        }
    }

    fun onActivityResult(code: Int) {
        if (code != REQUEST_BATTERY) return
        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        batteryReply?.success(pm.isIgnoringBatteryOptimizations(context.packageName))
        batteryReply = null
    }

    private fun openSettings(intent: Intent) {
        try {
            val a = activity
            if (a != null) a.startActivity(intent)
            else context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: Exception) {
            try {
                context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${context.packageName}")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (_: Exception) {
            }
        }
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

    /** Tells Dart when the default network changes, so Skibo rejoins at once.
     *  Android first reports the network Skibo started on: that is no change. */
    private fun watchNetwork() {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        try {
            cm.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                private var current: Network? = null
                private var reported = false

                override fun onAvailable(network: Network) {
                    if (network == current) return
                    current = network
                    if (reported) invoke("network")
                    reported = true
                }

                override fun onLost(network: Network) {
                    if (network == current) current = null
                }
            })
        } catch (_: Exception) {
        }
    }

    companion object {
        private const val PERMISSION_NOTIFICATIONS = 7301
        private const val REQUEST_BATTERY = 7302
    }
}
