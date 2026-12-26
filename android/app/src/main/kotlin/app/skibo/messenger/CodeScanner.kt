package app.skibo.messenger

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.os.Handler
import android.os.Looper
import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.LuminanceSource
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import io.flutter.plugin.common.MethodChannel.Result
import org.webrtc.VideoFrame
import org.webrtc.VideoSink
import org.webrtc.VideoTrack
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private const val LARGEST = 3200

/** Looks for a QR code in the pictures of a camera Skibo has open (a WebRTC
 * track), or in one picture. It all happens on this phone, and none is kept. */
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

    /** Answers with the code in a picture (a JPEG, PNG or such), or null. How large
     * the code is in it can't be known, so it is looked at in several sizes. */
    fun read(file: ByteArray, result: Result) = worker.execute {
        val text = runCatching {
            val whole = open(file)
            val longest = maxOf(whole.width, whole.height)
            listOf(1600, minOf(longest, LARGEST), 1200, 800).distinct()
                .firstNotNullOfOrNull { read(brightness(whole, it.toFloat() / longest)) }
        }.getOrNull()
        main.post { result.success(text) }
    }

    /** At most [LARGEST] pixels wide and high. */
    private fun open(file: ByteArray): Bitmap {
        val how = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(file, 0, file.size, how)
        how.inJustDecodeBounds = false
        how.inSampleSize = 1
        while (maxOf(how.outWidth, how.outHeight) / how.inSampleSize > LARGEST) how.inSampleSize *= 2
        return requireNotNull(BitmapFactory.decodeByteArray(file, 0, file.size, how))
    }

    private fun brightness(whole: Bitmap, scale: Float): LuminanceSource {
        val w = maxOf(1, (whole.width * scale).toInt())
        val h = maxOf(1, (whole.height * scale).toInt())
        val flat = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        Canvas(flat).apply {
            drawColor(Color.WHITE) // behind what is see-through
            drawBitmap(whole, null, Rect(0, 0, w, h), Paint(Paint.FILTER_BITMAP_FLAG))
        }
        val pixels = IntArray(w * h)
        flat.getPixels(pixels, 0, w, 0, 0, w, h)
        flat.recycle()
        return RGBLuminanceSource(w, h, pixels)
    }

    // The first way copes with shadows and uneven light, the second with blur.
    private fun read(picture: LuminanceSource): String? {
        for (black in listOf(HybridBinarizer(picture), GlobalHistogramBinarizer(picture))) {
            runCatching { reader.decode(BinaryBitmap(black), hints).text }.getOrNull()?.let { return it }
        }
        return null
    }
}
