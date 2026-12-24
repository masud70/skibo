package app.skibo.messenger

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.media.MediaMetadataRetriever
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.MethodChannel.Result
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/** The picker grants access to one source. Only opaque, process-local handles
 * reach Dart. Large attachments cross the channel in bounded batches. */
internal class Attachments(private val context: Context) {
    private val resolver = context.contentResolver
    private val main = Handler(Looper.getMainLooper())
    private val workers = Executors.newFixedThreadPool(3)
    private val drafts = ConcurrentHashMap<String, Uri>()
    private val inputs = ConcurrentHashMap<String, InputStream>()
    private data class Sink(val uri: Uri, val stream: OutputStream, val gallery: Boolean)
    private val outputs = ConcurrentHashMap<String, Sink>()
    private val voiceDir = File(context.cacheDir, "voice-drafts").apply {
        mkdirs()
        listFiles()?.forEach { it.delete() }
    }

    private fun io(reply: Result, task: () -> Any?) {
        workers.execute {
            try {
                val answer = task()
                main.post { reply.success(answer) }
            } catch (_: Exception) {
                main.post { reply.error("storage", "Could not access the attachment", null) }
            }
        }
    }

    private fun token() = UUID.randomUUID().toString()
    private fun open(uri: Uri): InputStream = if (uri.scheme == "file") {
        val file = File(requireNotNull(uri.path))
        require(file.canonicalFile.parentFile == voiceDir.canonicalFile)
        file.inputStream()
    } else requireNotNull(resolver.openInputStream(uri))

    fun chosen(uri: Uri, photo: Boolean, reply: Result) = io(reply) {
        require(uri.scheme == "content")
        if (photo) return@io photoBytes(uri)
        var name = ""
        var size = -1L
        runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
                if (it.moveToFirst()) {
                    name = it.getString(0).orEmpty()
                    if (!it.isNull(1)) size = it.getLong(1)
                }
            }
        }
        // Some cloud document providers omit the size. Never trust a
        // declared size to allocate a buffer or decide when to stop reading.
        if (size <= 0) size = open(uri).use { input ->
            val buffer = ByteArray(256 * 1024)
            var n = 0L
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                n += read
            }
            n
        }
        require(size > 0)
        val handle = token()
        val mime = resolver.getType(uri).orEmpty()
        drafts[handle] = uri
        mapOf("handle" to handle, "name" to name, "size" to size, "mime" to mime)
    }

    /** Share visible pixels without EXIF GPS tags. Original bytes can also
     * be sent, explicitly, via the general file picker. */
    private fun photoBytes(uri: Uri): ByteArray {
        val bitmap = if (Build.VERSION.SDK_INT >= 28) {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { d, info, _ ->
                d.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val w = info.size.width
                val h = info.size.height
                val scale = minOf(1.0, 2048.0 / maxOf(w, h))
                d.setTargetSize(maxOf(1, (w * scale).toInt()), maxOf(1, (h * scale).toInt()))
            }
        } else {
            val opt = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            open(uri).use { BitmapFactory.decodeStream(it, null, opt) }
            opt.inJustDecodeBounds = false
            while (maxOf(opt.outWidth, opt.outHeight) / opt.inSampleSize > 2048) opt.inSampleSize *= 2
            open(uri).use { requireNotNull(BitmapFactory.decodeStream(it, null, opt)) }
        }
        return try {
            val bytes = ByteArrayOutputStream()
            check(bitmap.compress(Bitmap.CompressFormat.JPEG, 86, bytes))
            bytes.toByteArray()
        } finally {
            bitmap.recycle()
        }
    }

    fun discard(handle: String) {
        val uri = drafts.remove(handle) ?: return
        if (uri.scheme == "file") File(requireNotNull(uri.path)).delete()
    }

    // A restored backup is not authority to access arbitrary content URIs.
    // Only MediaStore records in Skibo's primary-volume folders qualify.
    private fun describe(uri: Uri): String {
        require(uri.scheme == "content" && uri.authority == "media")
        require(uri.path.orEmpty().matches(Regex("/(external|external_primary)/(images|video|audio)/media/[0-9]+")))
        val columns = mutableListOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        columns.add(if (Build.VERSION.SDK_INT >= 29) MediaStore.MediaColumns.RELATIVE_PATH else MediaStore.MediaColumns.DATA)
        if (Build.VERSION.SDK_INT >= 30) columns.add(MediaStore.MediaColumns.IS_TRASHED)
        return requireNotNull(resolver.query(uri, columns.toTypedArray(), null, null, null)).use {
            require(it.moveToFirst())
            val name = it.getString(0)
            val size = it.getLong(1)
            val path = it.getString(2)
            require(name.startsWith("Skibo-") && !name.contains('/') && size > 0)
            val folder = if (Build.VERSION.SDK_INT >= 29) path else {
                File(path).parentFile!!.relativeTo(Environment.getExternalStorageDirectory()).path + "/"
            }
            require(folder in listOf("Pictures/Skibo/", "Movies/Skibo/", "Music/Skibo/"))
            require(Build.VERSION.SDK_INT < 30 || it.getInt(3) == 0)
            JSONObject().put("uri", uri.toString()).put("path", folder + name).put("size", size).toString()
        }
    }

    fun source(handle: String?, location: String?): Uri {
        if (handle != null) return requireNotNull(drafts[handle])
        val ref = JSONObject(requireNotNull(location))
        val uri = Uri.parse(ref.getString("uri"))
        require(describe(uri) == location)
        return uri
    }

    fun photo(location: String, reply: Result) = io(reply) { photoBytes(source(null, location)) }

    fun valid(location: String, size: Long, reply: Result) = io(reply) {
        runCatching {
            val uri = source(null, location)
            require(JSONObject(location).getLong("size") == size)
            resolver.openFileDescriptor(uri, "r")?.use { true } ?: false
        }.getOrDefault(false)
    }

    fun reader(handle: String?, location: String?, reply: Result) = io(reply) {
        val id = token()
        inputs[id] = open(source(handle, location))
        id
    }

    fun read(id: String, reply: Result) = io(reply) {
        val bytes = ByteArray(256 * 1024)
        val n = requireNotNull(inputs[id]).read(bytes)
        if (n < 0) null else if (n == bytes.size) bytes else bytes.copyOf(n)
    }

    fun close(id: String, reply: Result) = io(reply) { inputs.remove(id)?.close(); null }

    private fun sink(uri: Uri, gallery: Boolean): String {
        val id = token()
        outputs[id] = Sink(uri, requireNotNull(resolver.openOutputStream(uri, "w")).buffered(256 * 1024), gallery)
        return id
    }

    fun export(uri: Uri, reply: Result) = io(reply) {
        require(uri.scheme == "content")
        sink(uri, false)
    }

    @Suppress("DEPRECATION")
    fun gallery(kind: String, mime: String, reply: Result) = io(reply) {
        val (folder, collection, type) = when (kind) {
            "photo" -> Triple(Environment.DIRECTORY_PICTURES, MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "image/jpeg")
            "video" -> Triple(Environment.DIRECTORY_MOVIES, MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                if (mime.startsWith("video/")) mime else "video/mp4")
            "audio", "voice" -> Triple(Environment.DIRECTORY_MUSIC, MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                if (mime.startsWith("audio/")) mime else "audio/mp4")
            else -> error("Unknown media type")
        }
        val suffix = when (type) {
            "audio/mp4" -> "m4a"
            "image/jpeg" -> "jpg"
            else -> MimeTypeMap.getSingleton().getExtensionFromMimeType(type)
                ?: if (kind == "video") "mp4" else "mp3"
        }
        val name = "Skibo-${token()}.$suffix"
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, type)
            if (Build.VERSION.SDK_INT >= 29) {
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$folder/Skibo/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            } else {
                val dir = File(Environment.getExternalStoragePublicDirectory(folder), "Skibo")
                dir.mkdirs()
                put(MediaStore.MediaColumns.DATA, File(dir, name).path)
            }
        }
        val uri = requireNotNull(resolver.insert(collection, values))
        try {
            sink(uri, true)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
    }

    fun write(id: String, bytes: ByteArray, reply: Result) = io(reply) {
        requireNotNull(outputs[id]).stream.write(bytes)
        null
    }

    fun finish(id: String, ok: Boolean, reply: Result) = io(reply) {
        val sink = requireNotNull(outputs.remove(id))
        var saved = false
        try {
            sink.stream.close()
            if (!ok || !sink.gallery) return@io null
            val values = ContentValues()
            if (Build.VERSION.SDK_INT >= 29) {
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            } else {
                val size = resolver.openFileDescriptor(sink.uri, "r")!!.use { it.statSize }
                values.put(MediaStore.MediaColumns.SIZE, size)
            }
            check(resolver.update(sink.uri, values, null, null) == 1)
            val ref = describe(sink.uri)
            saved = true
            ref
        } finally {
            if (sink.gallery && !saved) resolver.delete(sink.uri, null, null)
        }
    }

    private var recorder: MediaRecorder? = null
    private var recording: File? = null

    @Suppress("DEPRECATION")
    fun startVoice(): Boolean {
        if (recorder != null) return false
        return try {
            val file = File.createTempFile("voice-", ".m4a", voiceDir)
            recording = file
            val r = if (Build.VERSION.SDK_INT >= 31) MediaRecorder(context) else MediaRecorder()
            recorder = r
            r.setAudioSource(MediaRecorder.AudioSource.MIC)
            r.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            r.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            r.setAudioSamplingRate(44100)
            r.setAudioEncodingBitRate(96000)
            r.setOutputFile(file.absolutePath)
            r.prepare()
            r.start()
            true
        } catch (_: Exception) {
            stopVoice(false)
            false
        }
    }

    fun stopVoice(keep: Boolean): Map<String, Any>? {
        val r = recorder ?: return null
        recorder = null
        val file = recording!!
        recording = null
        val ok = runCatching { r.stop() }.isSuccess
        r.release()
        if (!ok || !keep || file.length() == 0L) {
            file.delete()
            return null
        }
        val handle = token()
        drafts[handle] = Uri.fromFile(file)
        // How long it plays, from the file itself; the app counts its own if this fails.
        val ms = runCatching {
            MediaMetadataRetriever().run {
                try {
                    setDataSource(file.absolutePath)
                    extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                } finally {
                    release()
                }
            }
        }.getOrNull() ?: 0L
        return mapOf("handle" to handle, "size" to file.length(), "mime" to "audio/mp4", "duration" to ms)
    }
}
