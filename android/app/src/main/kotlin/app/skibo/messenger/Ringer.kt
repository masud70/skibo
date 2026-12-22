package app.skibo.messenger

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * The phone's own ringtone for incoming calls, for as long as the call
 * rings (respecting silent and vibrate modes), and the ringback tone the
 * caller hears while waiting.
 */
class Ringer(private val context: Context) {
    private var tone: Ringtone? = null
    private var vibrating = false
    private var back: ToneGenerator? = null

    private val vibrator: Vibrator? by lazy {
        if (Build.VERSION.SDK_INT >= 31) {
            (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
    }

    fun ring() {
        if (tone != null || vibrating) return
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val mode = audio.ringerMode
        if (mode == AudioManager.RINGER_MODE_NORMAL) {
            try {
                val uri = RingtoneManager.getActualDefaultRingtoneUri(context, RingtoneManager.TYPE_RINGTONE)
                    ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                tone = RingtoneManager.getRingtone(context, uri)?.apply {
                    audioAttributes = AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                        .build()
                    if (Build.VERSION.SDK_INT >= 28) isLooping = true
                    play()
                }
            } catch (_: Exception) {
                tone = null
            }
        }
        if (mode != AudioManager.RINGER_MODE_SILENT) {
            val v = vibrator ?: return
            val pattern = longArrayOf(0, 900, 1100)
            if (Build.VERSION.SDK_INT >= 26) {
                v.vibrate(VibrationEffect.createWaveform(pattern, 1), AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE).build())
            } else {
                @Suppress("DEPRECATION")
                v.vibrate(pattern, 1)
            }
            vibrating = true
        }
    }

    fun stop() {
        try {
            tone?.stop()
        } catch (_: Exception) {
        }
        tone = null
        if (vibrating) vibrator?.cancel()
        vibrating = false
    }

    fun ringback(on: Boolean) {
        try {
            back?.stopTone()
            back?.release()
        } catch (_: Exception) {
        }
        back = null
        if (!on) return
        try {
            back = ToneGenerator(AudioManager.STREAM_VOICE_CALL, 70).apply {
                startTone(ToneGenerator.TONE_SUP_RINGTONE)
            }
        } catch (_: Exception) {
            back = null
        }
    }
}
