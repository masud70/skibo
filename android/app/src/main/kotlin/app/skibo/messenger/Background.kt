package app.skibo.messenger

import android.app.ActivityManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.PowerManager
import androidx.core.content.ContextCompat

/**
 * Whether Android lets Skibo run in the background. Skibo can't be used
 * without: there is no push server to wake it, so nothing would arrive. When
 * the user takes the permission away later, a notification says so, for as
 * long as it is missing.
 */
object Background {
    private const val PREFS = "skibo"
    private const val KEY_TOLD = "backgroundTold"

    /** Android's own name for it is hidden from apps, but it is sent to them. */
    private const val CHANGED = "android.os.action.POWER_SAVE_WHITELIST_CHANGED"

    /** The user said yes to "always run in the background". */
    fun unoptimized(context: Context) =
        context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName)

    /** "Restricted" under the app's battery settings. It wins over that yes. */
    fun restricted(context: Context) = Build.VERSION.SDK_INT >= 28 &&
        context.getSystemService(ActivityManager::class.java).isBackgroundRestricted

    fun allowed(context: Context) = unoptimized(context) && !restricted(context)

    /** Android says at once when the permission is given or taken away. */
    fun watch(context: Context) {
        ContextCompat.registerReceiver(context, object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                check(context)
                SkiboApplication.of(context).platform.invoke("permissions")
            }
        }, IntentFilter(CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
        check(context)
    }

    /** Shows the notification or takes it back. Before there is an account, Skibo itself asks. */
    fun check(context: Context) {
        val notes = SkiboApplication.of(context).platform.notes
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (SkiboService.reachable(context) && !allowed(context)) {
            // A sound the first time only, also when it was swiped away.
            if (notes.backgroundOff(silent = prefs.getBoolean(KEY_TOLD, false))) {
                prefs.edit().putBoolean(KEY_TOLD, true).apply()
            }
            return
        }
        notes.cancelBackgroundOff()
        if (prefs.contains(KEY_TOLD)) {
            // Allowed again: Android had stopped the service.
            prefs.edit().remove(KEY_TOLD).apply()
            SkiboService.refresh(context)
        }
    }
}
