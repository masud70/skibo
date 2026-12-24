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
    private data class Sink(val uri: Uri, val stream: OutputStream, val name: String?, val file: File?)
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

    /** The audio on this phone, newest first. Not ringtones and the like, and
     * not what Skibo saved itself: those have no names to tell them apart. */
    fun audio(reply: Result) = io(reply) {
        val columns = arrayOf(MediaStore.Audio.Media._ID, MediaStore.Audio.Media.TITLE, MediaStore.Audio.Media.ARTIST,
            MediaStore.Audio.Media.DURATION, MediaStore.Audio.Media.SIZE)
        val sounds = listOf(MediaStore.Audio.Media.IS_RINGTONE, MediaStore.Audio.Media.IS_ALARM,
            MediaStore.Audio.Media.IS_NOTIFICATION).joinToString("") { " AND ($it IS NULL OR $it=0)" }
        val list = mutableListOf<Map<String, Any>>()
        requireNotNull(resolver.query(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, columns,
            "${MediaStore.Audio.Media.SIZE}>0 AND ${MediaStore.Audio.Media.DISPLAY_NAME} NOT LIKE ?$sounds",
            arrayOf("Skibo-%"), "${MediaStore.Audio.Media.DATE_ADDED} DESC")).use {
            while (it.moveToNext()) list.add(mapOf(
                "id" to it.getLong(0),
                "title" to it.getString(1).orEmpty(),
                "artist" to it.getString(2).orEmpty().takeIf { name -> name != MediaStore.UNKNOWN_STRING }.orEmpty(),
                "ms" to it.getLong(3),
                "size" to it.getLong(4)))
        }
        list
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
            opt.inSampleSize = 1 // it starts as 0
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
        val volume = "/(external|external_primary)"
        val media = uri.path.orEmpty().matches(Regex("$volume/(images|video|audio)/media/[0-9]+"))
        require(media || uri.path.orEmpty().matches(Regex("$volume/(downloads|file)/[0-9]+")))
        val columns = mutableListOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        columns.add(if (Build.VERSION.SDK_INT >= 29) MediaStore.MediaColumns.RELATIVE_PATH else MediaStore.MediaColumns.DATA)
        if (Build.VERSION.SDK_INT >= 30) columns.add(MediaStore.MediaColumns.IS_TRASHED)
        return requireNotNull(resolver.query(uri, columns.toTypedArray(), null, null, null)).use {
            require(it.moveToFirst())
            val name = it.getString(0)
            val size = it.getLong(1)
            val path = it.getString(2)
            require((name.startsWith("Skibo-") || !media) && !name.contains('/') && size > 0)
            val folder = if (Build.VERSION.SDK_INT >= 29) path else {
                File(path).parentFile!!.relativeTo(Environment.getExternalStorageDirectory()).path + "/"
            }
            require(folder in if (media) listOf("Pictures/Skibo/", "Movies/Skibo/", "Music/Skibo/")
                else listOf("Download/Skibo/"))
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

    // Only the unchanged item Skibo published, never a picker URI or a
    // moved/renamed file. Android may also refuse deletion after reinstall.
    fun delete(location: String, size: Long, reply: Result) = io(reply) {
        runCatching {
            val uri = source(null, location)
            require(JSONObject(location).getLong("size") == size)
            if (Build.VERSION.SDK_INT >= 29) {
                val columns = arrayOf(MediaStore.MediaColumns.OWNER_PACKAGE_NAME)
                resolver.query(uri, columns, null, null, null).use {
                    require(it != null && it.moveToFirst() && it.getString(0) == context.packageName)
                }
            }
            resolver.delete(uri, null, null) == 1
        }.getOrDefault(false)
    }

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

    /** Finds the saved file, and lets [open] show it in another app. */
    fun view(location: String, reply: Result, open: (Uri, String) -> Boolean) {
        workers.execute {
            val found = runCatching {
                val uri = source(null, location)
                uri to (resolver.getType(uri) ?: "application/octet-stream")
            }.getOrNull()
            main.post { reply.success(found != null && open(found.first, found.second)) }
        }
    }

    /** The sender's name for a file, made fit for any storage; a long one is cut before its ending. */
    private fun fileName(label: String): String {
        val clean = label.replace(Regex("[\\\\/:*?\"<>|\\x00-\\x1f\\x7f]"), "_").trim().trimStart('.').ifEmpty { "File" }
        val dot = clean.lastIndexOf('.').takeIf { it > 0 && clean.length - it <= 12 } ?: clean.length
        var base = clean.substring(0, dot)
        val ending = clean.substring(dot)
        while (base.length > 1 && (base + ending).toByteArray().size > 200) {
            base = base.dropLast(if (base.last().isLowSurrogate()) 2 else 1)
        }
        return base + ending
    }

    private fun ending(name: String) = File(name).extension.let { if (it.isEmpty()) "" else ".$it" }

    /** Before Android 10 the app itself picks a name that is free: "report (1).pdf".
     * MediaStore may still list a file that was deleted without its knowledge. */
    @Suppress("DEPRECATION")
    private fun reserve(dir: File, name: String): File {
        val base = name.removeSuffix(ending(name))
        for (n in 0..999) {
            val file = File(dir, if (n == 0) name else "$base ($n)${ending(name)}")
            if (file.exists()) continue
            resolver.delete(MediaStore.Files.getContentUri("external"),
                "${MediaStore.MediaColumns.DATA}=?", arrayOf(file.path))
            if (file.createNewFile()) return file
        }
        error("No free name")
    }

    /** Photos, videos and audio go to the gallery folders, any other file to
     * Download/Skibo as [label]. Its type follows from its own ending: what
     * the sender claims could only add a wrong one. */
    @Suppress("DEPRECATION")
    fun gallery(kind: String, mime: String, label: String, reply: Result) = io(reply) {
        val other = kind == "file"
        val (folder, collection, type) = when (kind) {
            "photo" -> Triple(Environment.DIRECTORY_PICTURES, MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "image/jpeg")
            "video" -> Triple(Environment.DIRECTORY_MOVIES, MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                if (mime.startsWith("video/")) mime else "video/mp4")
            "audio", "voice" -> Triple(Environment.DIRECTORY_MUSIC, MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                if (mime.startsWith("audio/")) mime else "audio/mp4")
            "file" -> Triple(Environment.DIRECTORY_DOWNLOADS,
                if (Build.VERSION.SDK_INT >= 29) MediaStore.Downloads.EXTERNAL_CONTENT_URI
                else MediaStore.Files.getContentUri("external"),
                MimeTypeMap.getSingleton().getMimeTypeFromExtension(File(label).extension.lowercase())
                    ?: "application/octet-stream")
            else -> error("Unknown media type")
        }
        val suffix = when (type) {
            "audio/mp4" -> "m4a"
            "image/jpeg" -> "jpg"
            else -> MimeTypeMap.getSingleton().getExtensionFromMimeType(type)
                ?: if (kind == "video") "mp4" else "mp3"
        }
        // Android mixes up two files that are written under one name at the
        // same time: this one gets its own name when it is complete.
        val own = if (other) fileName(label) else null
        val name = if (own == null) "Skibo-${token()}.$suffix" else token() + ending(own)
        var file: File? = null
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, type)
            if (Build.VERSION.SDK_INT >= 29) {
                put(MediaStore.MediaColumns.RELATIVE_PATH, "$folder/Skibo/")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            } else {
                val dir = File(Environment.getExternalStoragePublicDirectory(folder), "Skibo")
                dir.mkdirs()
                val path = if (own != null) reserve(dir, own).also { file = it } else File(dir, name)
                put(MediaStore.MediaColumns.DISPLAY_NAME, path.name)
                put(MediaStore.MediaColumns.DATA, path.path)
            }
        }
        var uri: Uri? = null
        try {
            uri = requireNotNull(resolver.insert(collection, values))
            val id = token()
            val stream = requireNotNull(resolver.openOutputStream(uri, "w")).buffered(256 * 1024)
            outputs[id] = Sink(uri, stream, own, file)
            id
        } catch (e: Exception) {
            uri?.let { resolver.delete(it, null, null) }
            file?.delete()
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
            if (!ok) return@io null
            val values = ContentValues()
            if (Build.VERSION.SDK_INT >= 29) {
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                if (sink.name != null) values.put(MediaStore.MediaColumns.DISPLAY_NAME, sink.name)
            } else {
                val size = resolver.openFileDescriptor(sink.uri, "r")!!.use { it.statSize }
                values.put(MediaStore.MediaColumns.SIZE, size)
            }
            // One at a time, so that Android sees which names are taken: "report (1).pdf".
            synchronized(outputs) { check(resolver.update(sink.uri, values, null, null) == 1) }
            val ref = describe(sink.uri)
            saved = true
            ref
        } finally {
            if (!saved) {
                resolver.delete(sink.uri, null, null)
                sink.file?.delete()
            }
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
