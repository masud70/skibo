package app.skibo.messenger

import android.os.Handler
import android.os.Looper
import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.LuminanceSource
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import io.flutter.plugin.common.MethodChannel.Result
import org.webrtc.VideoFrame
import org.webrtc.VideoSink
import org.webrtc.VideoTrack
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** Looks for a QR code in the pictures of a camera Skibo has open (a WebRTC
 * track). It all happens on this phone, and no picture is kept. */
internal class CodeScanner : VideoSink {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val busy = AtomicBoolean()
    private val reader = QRCodeReader()
    private val hints = mapOf(DecodeHintType.TRY_HARDER to true)
    private var track: VideoTrack? = null
    private var reply: Result? = null

    /** Answers with the first code the camera [id] sees, or null once stopped. */
    fun start(id: String, result: Result) {
        stop()
        val camera = FlutterWebRTCPlugin.sharedSingleton?.getLocalTrack(id)?.track as? VideoTrack
            ?: return result.success(null)
        reply = result
        track = camera
        camera.addSink(this)
    }

    fun stop(found: String? = null) {
        track?.let { runCatching { it.removeSink(this) } }
        track = null
        reply?.success(found)
        reply = null
    }

    /** On the camera's thread: takes the brightness out, and leaves the reading
     * to another thread. Pictures that come meanwhile are skipped. */
    override fun onFrame(frame: VideoFrame) {
        if (!busy.compareAndSet(false, true)) return
        val picture = runCatching { brightness(frame) }.getOrNull()
        if (picture == null) return busy.set(false)
        worker.execute {
            val text = read(picture)
            busy.set(false)
            if (text != null) main.post { stop(text) }
        }
    }

    private fun brightness(frame: VideoFrame): LuminanceSource? {
        val yuv = frame.buffer.toI420() ?: return null
        try {
            val w = yuv.width
            val h = yuv.height
            val bytes = ByteArray(w * h)
            val y = yuv.dataY
            for (row in 0 until h) {
                y.position(row * yuv.strideY)
                y.get(bytes, row * w, w)
            }
            return PlanarYUVLuminanceSource(bytes, w, h, 0, 0, w, h, false)
        } finally {
            yuv.release()
        }
    }

    // The first way copes with shadows and uneven light, the second with blur.
    private fun read(picture: LuminanceSource): String? {
        for (black in listOf(HybridBinarizer(picture), GlobalHistogramBinarizer(picture))) {
            runCatching { reader.decode(BinaryBitmap(black), hints).text }.getOrNull()?.let { return it }
        }
        return null
    }
}
