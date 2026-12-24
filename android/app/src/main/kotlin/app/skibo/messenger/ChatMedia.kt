package app.skibo.messenger

import android.content.Context
import android.media.MediaDataSource
import android.media.MediaPlayer
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.view.TextureRegistry


/** Playback uses the selected content URI or the completed gallery item. */
internal class ChatMedia(private val context: Context, private val textures: TextureRegistry) {
    private val main = Handler(Looper.getMainLooper())

    private class Source(private val bytes: ByteArray) : MediaDataSource() {
        override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
            if (position < 0 || position >= bytes.size) return -1
            val n = minOf(size, bytes.size - position.toInt())
            bytes.copyInto(buffer, offset, position.toInt(), position.toInt() + n)
            return n
        }
        override fun getSize() = bytes.size.toLong()
        override fun close() {}
    }

    private var player: MediaPlayer? = null
    private var surface: TextureRegistry.SurfaceProducer? = null
    private var preparing: Result? = null
    private var session = -1

    private fun release() {
        val old = player
        player = null
        old?.release()
        surface?.release()
        surface = null
        preparing?.success(null)
        preparing = null
    }

    fun prepare(id: Int, bytes: ByteArray?, uri: Uri?, video: Boolean, result: Result) {
        release()
        session = id
        preparing = result
        try {
            val p = MediaPlayer()
            player = p
            if (video) {
                val texture = textures.createSurfaceProducer()
                surface = texture
                texture.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                    override fun onSurfaceAvailable() {
                        if (player === p) p.setSurface(texture.surface)
                    }
                    override fun onSurfaceCleanup() {
                        if (player === p) p.setSurface(null)
                    }
                })
                p.setSurface(texture.surface)
            }
            p.setOnErrorListener { _, _, _ ->
                if (player === p) release()
                true
            }
            p.setOnPreparedListener {
                if (player !== p) return@setOnPreparedListener
                val width = p.videoWidth
                val height = p.videoHeight
                if (p.duration <= 0 || video && (width !in 1..8192 || height !in 1..8192)) {
                    release()
                    return@setOnPreparedListener
                }
                surface?.setSize(width, height)
                preparing = null
                result.success(mapOf("duration" to p.duration, "width" to width, "height" to height,
                    "texture" to surface?.id()))
            }
            if (uri != null) p.setDataSource(context, uri) else p.setDataSource(Source(requireNotNull(bytes)))
            p.prepareAsync()
        } catch (_: Exception) {
            release()
        }
    }

    fun control(id: Int, action: String, position: Int?): Map<String, Any>? {
        if (id != session) return null
        if (action == "close") {
            release()
            return null
        }
        val p = player ?: return null
        if (preparing != null) return null
        return try {
            when (action) {
                "play" -> p.start()
                "pause" -> p.pause()
                "seek" -> p.seekTo((position ?: 0).coerceIn(0, p.duration))
            }
            mapOf("playing" to p.isPlaying, "position" to p.currentPosition)
        } catch (_: Exception) {
            release()
            null
        }
    }

}
