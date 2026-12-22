package app.skibo.messenger

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.Ringtone
import android.media.RingtoneManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * The ringtone for incoming calls, for as long as the call rings (respecting
 * silent and vibrate modes): Skibo's own "Flight" unless the person chose the
 * phone's ringtone under You. Also the ringback tone the caller hears while
 * waiting, and short previews of Skibo's sounds.
 */
class Ringer(private val context: Context) {
    private var tone: Ringtone? = null
    private var player: MediaPlayer? = null
    private var sample: MediaPlayer? = null
    private var sampleTone: Ringtone? = null
    private val main = Handler(Looper.getMainLooper())
    private val prefs = context.getSharedPreferences("skibo", Context.MODE_PRIVATE)

    /** [SKIBO] (the default) or [PHONE]. */
    var choice: String
        get() = prefs.getString(KEY_TONE, SKIBO) ?: SKIBO
        set(v) = prefs.edit().putString(KEY_TONE, v).apply()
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
        if (tone != null || player != null || vibrating) return
        stopPreview()
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val mode = audio.ringerMode
        if (mode == AudioManager.RINGER_MODE_NORMAL && choice == SKIBO) {
            player = play(R.raw.skibo_ring, AudioAttributes.USAGE_NOTIFICATION_RINGTONE, loop = true)
        }
        if (mode == AudioManager.RINGER_MODE_NORMAL && player == null) {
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
            player?.stop()
        } catch (_: Exception) {
        }
        player?.release()
        player = null
        tone = null
        if (vibrating) vibrator?.cancel()
        vibrating = false
    }

    /** Plays [what] once, for choosing: "ring", "phone" (the phone's ringtone) or "note".
     *  A ringtone is heard for [PREVIEW_MS] at most. */
    fun preview(what: String) {
        stopPreview()
        when (what) {
            "ring" -> {
                sample = play(R.raw.skibo_ring, AudioAttributes.USAGE_NOTIFICATION_RINGTONE, loop = false)
                main.postDelayed(::stopPreview, PREVIEW_MS)
            }
            "note" -> sample = play(R.raw.skibo_note, AudioAttributes.USAGE_NOTIFICATION, loop = false)
            "phone" -> try {
                val uri = RingtoneManager.getActualDefaultRingtoneUri(context, RingtoneManager.TYPE_RINGTONE)
                    ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                sampleTone = RingtoneManager.getRingtone(context, uri)?.apply { play() }
                main.postDelayed(::stopPreview, PREVIEW_MS)
            } catch (_: Exception) {
            }
        }
    }

    fun stopPreview() {
        main.removeCallbacksAndMessages(null)
        try {
            sample?.stop()
            sampleTone?.stop()
        } catch (_: Exception) {
        }
        sample?.release()
        sample = null
        sampleTone = null
    }

    private fun play(res: Int, usage: Int, loop: Boolean): MediaPlayer? = try {
        MediaPlayer().apply {
            setAudioAttributes(AudioAttributes.Builder()
                .setUsage(usage)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build())
            context.resources.openRawResourceFd(res).use { setDataSource(it.fileDescriptor, it.startOffset, it.length) }
            isLooping = loop
            prepare()
            start()
        }
    } catch (_: Exception) {
        null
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

    companion object {
        const val SKIBO = "skibo"
        const val PHONE = "phone"
        private const val KEY_TONE = "ringtone"
        /** How long a ringtone preview plays; the Play button in Dart matches it. */
        const val PREVIEW_MS = 10_000L
    }
}
