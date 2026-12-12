package io.github.prosamik.mirrorhowl.service

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.os.StatFs
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.github.prosamik.mirrorhowl.net.MirrorConnection
import io.github.prosamik.mirrorhowl.protocol.ByteReader
import io.github.prosamik.mirrorhowl.protocol.ByteWriter
import io.github.prosamik.mirrorhowl.protocol.Channel
import io.github.prosamik.mirrorhowl.protocol.FileAck
import io.github.prosamik.mirrorhowl.protocol.FileBegin
import io.github.prosamik.mirrorhowl.protocol.FileEnd
import io.github.prosamik.mirrorhowl.protocol.FileNames
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.MessageType
import io.github.prosamik.mirrorhowl.protocol.MirrorProtocol
import java.io.IOException
import java.io.OutputStream

/** A file in Downloads/Mirror Howl. */
data class ReceivedItem(val name: String, val uri: Uri, val size: Long, val mimeType: String?, val addedSeconds: Long)

/** Files on channel 3 (docs/protocol.md, Files): to Downloads/Mirror Howl through MediaStore, and to the Mac. */
object Files {
    const val FOLDER = "Download/Mirror Howl/"

    fun mimeType(name: String): String? =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())

    /** The Mac describes files by uniform type identifier; the common ones, from the MIME type. */
    fun uti(mime: String?): String? = when (mime) {
        "image/jpeg" -> "public.jpeg"
        "image/png" -> "public.png"
        "image/heic" -> "public.heic"
        "image/gif" -> "com.compuserve.gif"
        "image/webp" -> "org.webmproject.webp"
        "video/mp4" -> "public.mpeg-4"
        "video/quicktime" -> "com.apple.quicktime-movie"
        "application/pdf" -> "com.adobe.pdf"
        "text/plain" -> "public.plain-text"
        "application/zip" -> "public.zip-archive"
        else -> null
    }

    /** What is in Downloads/Mirror Howl (files this app saved), newest first. */
    fun list(context: Context): List<ReceivedItem> {
        val uri = MediaStore.Downloads.EXTERNAL_CONTENT_URI
        val cols = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE,
            MediaStore.MediaColumns.MIME_TYPE, MediaStore.MediaColumns.DATE_ADDED)
        val out = ArrayList<ReceivedItem>()
        context.contentResolver.query(uri, cols, "${MediaStore.MediaColumns.RELATIVE_PATH}=? AND ${MediaStore.MediaColumns.IS_PENDING}=0",
            arrayOf(FOLDER), "${MediaStore.MediaColumns.DATE_ADDED} DESC")?.use { c ->
            while (c.moveToNext()) {
                out += ReceivedItem(c.getString(1), android.content.ContentUris.withAppendedId(uri, c.getLong(0)), c.getLong(2), c.getString(3), c.getLong(4))
            }
        }
        return out
    }

    /** Receives files from the Mac; one per transfer id, at most 4 at once. Used from the reader thread only. */
    class Receiver(private val context: Context, private val onEvent: (Event) -> Unit) {
        sealed interface Event {
            data class Started(val name: String) : Event
            data class Progress(val name: String, val received: Long, val total: Long) : Event
            /** `from`: the sending device's name when it is not the Mac (relayed through it, or a direct link). */
            data class Finished(val item: ReceivedItem, val from: String? = null) : Event
            data class Failed(val name: String, val error: String) : Event
        }

        private class Active(val begin: FileBegin, val uri: Uri, val out: OutputStream, var received: Long = 0, var reported: Long = 0,
                             val startedAt: Long = android.os.SystemClock.elapsedRealtime())
        private val active = HashMap<Long, Active>()

        /** Handles one file frame; returns the ack to send back, if any. */
        fun handle(frame: Frame): FileAck? = when (frame.type) {
            MessageType.FILE_BEGIN -> runCatching { frame.decode<FileBegin>() }.getOrNull()?.let { start(it) }
            MessageType.FILE_CHUNK -> chunk(frame.payload)
            MessageType.FILE_END -> runCatching { frame.decode<FileEnd>() }.getOrNull()?.let { finish(it.transferId) }
            MessageType.FILE_CANCEL -> {
                runCatching { frame.decode<FileEnd>() }.getOrNull()?.let { end ->
                    active.remove(end.transferId)?.let { discard(it); onEvent(Event.Failed(it.begin.name, "The sender cancelled.")) }
                }
                null
            }
            else -> null
        }

        private fun start(b: FileBegin): FileAck? {
            fun reject(message: String): FileAck { onEvent(Event.Failed(b.name, message)); return FileAck(message, false, null, b.transferId) }
            if (b.size < 0 || b.size > MirrorProtocol.MAX_FILE_SIZE) return reject("The file is larger than the 2 GB limit.")
            if (active.containsKey(b.transferId)) return reject("A transfer with this id is already running.")
            if (active.size >= 4) return reject("Too many files at once. Try again when the others are done.")
            val free = StatFs(Environment.getExternalStorageDirectory().path).availableBytes
            if (free < b.size + 50L * 1024 * 1024) return reject("Not enough free space for ${FileNames.sanitize(b.name)}.")
            val existing = list(context).map { it.name }.toSet()
            val name = FileNames.unique(b.name) { it in existing }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.RELATIVE_PATH, FOLDER)
                put(MediaStore.MediaColumns.IS_PENDING, 1) // hidden until every byte arrived
                mimeType(name)?.let { put(MediaStore.MediaColumns.MIME_TYPE, it) }
            }
            return try {
                val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: return reject("Could not create the file.")
                val out = context.contentResolver.openOutputStream(uri) ?: return reject("Could not create the file.")
                active[b.transferId] = Active(b, uri, out.buffered(256 * 1024))
                onEvent(Event.Started(name))
                null
            } catch (e: Exception) {
                reject("Could not create the file: ${e.message}")
            }
        }

        private fun chunk(payload: ByteArray): FileAck? {
            val r = ByteReader(payload)
            val id = runCatching { r.u32() }.getOrNull() ?: return null
            val t = active[id] ?: return null
            val n = r.remaining
            t.received += n
            if (t.received > t.begin.size) return fail(t, "More data arrived than announced.")
            try { t.out.write(payload, 4, n) } catch (e: IOException) { return fail(t, "Could not write the file: ${e.message}") }
            if (t.received - t.reported >= maxOf(t.begin.size / 100, 4L * 1024 * 1024) || t.received == t.begin.size) {
                t.reported = t.received
                onEvent(Event.Progress(t.begin.name, t.received, t.begin.size))
            }
            return null
        }

        private fun finish(id: Long): FileAck? {
            val t = active.remove(id) ?: return null
            if (t.received != t.begin.size) {
                discard(t)
                val m = "The file arrived incomplete (${t.received} of ${t.begin.size} bytes)."
                onEvent(Event.Failed(t.begin.name, m))
                return FileAck(m, false, null, id)
            }
            return try {
                t.out.close()
                context.contentResolver.update(t.uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
                val item = list(context).firstOrNull { it.uri == t.uri } ?: ReceivedItem(t.begin.name, t.uri, t.received, null, System.currentTimeMillis() / 1000)
                val ms = android.os.SystemClock.elapsedRealtime() - t.startedAt
                android.util.Log.i("Files", "received ${item.name} (${t.received} bytes) from ${t.begin.fromName ?: "the Mac"} in $ms ms")
                onEvent(Event.Finished(item, t.begin.fromName))
                FileAck(null, true, item.name, id)
            } catch (e: Exception) {
                discard(t)
                val m = "Could not save the file: ${e.message}"
                onEvent(Event.Failed(t.begin.name, m))
                FileAck(m, false, null, id)
            }
        }

        private fun fail(t: Active, message: String): FileAck {
            active.remove(t.begin.transferId)
            discard(t)
            onEvent(Event.Failed(t.begin.name, message))
            return FileAck(message, false, null, t.begin.transferId)
        }

        private fun discard(t: Active) {
            runCatching { t.out.close() }
            runCatching { context.contentResolver.delete(t.uri, null, null) }
        }

        /** The connection ended: partial files go away. */
        fun cancelAll() {
            active.values.forEach { discard(it) }
            active.clear()
        }
    }

    /**
     * Sends one file (begin, 256 KB chunks, end) with [write], which must block until the network took each frame, so
     * memory stays flat: the Mac connection, or a direct link. `to` asks the Mac to pass it to that device; `from` and
     * `fromName` say who sends it on a direct link. Blocking: call it off the main thread. Returns the name sent after
     * `fileEnd`; the `fileAck` comes separately. [stop] is checked before each chunk (a failure ack came early).
     */
    fun send(context: Context, uri: Uri, transferId: Long, write: (Frame) -> Unit, to: String? = null, from: String? = null, fromName: String? = null,
             stop: () -> String? = { null }, progress: (String, Long, Long) -> Unit): String {
        val resolver = context.contentResolver
        var size = -1L
        resolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { c ->
            if (c.moveToFirst() && !c.isNull(0)) size = c.getLong(0)
        }
        val mime = resolver.getType(uri)
        val name = displayName(context, uri, mime)
        if (size < 0) size = resolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1
        if (size < 0) throw IOException("The size of $name is unknown.")
        if (size > MirrorProtocol.MAX_FILE_SIZE) throw IOException("$name is larger than the 2 GB limit.")
        write(Frame.json(MessageType.FILE_BEGIN, FileBegin(contentType = uti(mime ?: mimeType(name)), from = from, fromName = fromName, name = name,
            size = size, to = to, transferId = transferId), Channel.FILE))
        var sent = 0L
        try {
            resolver.openInputStream(uri)?.use { input ->
                val buf = ByteArray(MirrorProtocol.FILE_CHUNK_SIZE)
                while (sent < size) {
                    stop()?.let { throw IOException(it) }
                    val n = readChunk(input, buf)
                    if (n <= 0) break
                    val payload = ByteWriter(n + 4).u32(transferId).bytes(buf, 0, n).toByteArray()
                    write(Frame(MessageType.FILE_CHUNK, Channel.FILE, payload))
                    sent += n
                    progress(name, sent, size)
                }
            } ?: throw IOException("Could not open $name.")
            if (sent != size) throw IOException("$name changed while it was being sent.")
            write(Frame.json(MessageType.FILE_END, FileEnd(transferId), Channel.FILE))
        } catch (e: IOException) {
            runCatching { write(Frame.json(MessageType.FILE_CANCEL, FileEnd(transferId), Channel.FILE)) }
            throw e
        }
        return name
    }

    /**
     * A name people recognize. The photo picker names items by their media number ("1000000028.png"), so a name that
     * is only digits becomes "Photo 2026-12-12 10.25.33.png" (or Video), from when it was taken when Android says.
     */
    fun displayName(context: Context, uri: Uri, mime: String?): String {
        val resolver = context.contentResolver
        fun column(col: String): String? = runCatching {
            resolver.query(uri, arrayOf(col), null, null, null)?.use { c -> if (c.moveToFirst() && !c.isNull(0)) c.getString(0) else null }
        }.getOrNull()?.takeIf { it.isNotBlank() }
        val given = column(OpenableColumns.DISPLAY_NAME) ?: column(MediaStore.MediaColumns.DISPLAY_NAME) ?: uri.lastPathSegment?.substringAfterLast('/')
        val ext = given?.substringAfterLast('.', "")?.takeIf { it.isNotEmpty() && it.length <= 5 }
            ?: mime?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) }
        if (given != null && !given.substringBeforeLast('.').all { it.isDigit() }) return given
        val taken = runCatching {
            resolver.query(uri, arrayOf(MediaStore.MediaColumns.DATE_TAKEN), null, null, null)?.use { c -> if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else null }
        }.getOrNull()?.takeIf { it > 0 } ?: System.currentTimeMillis()
        return FileNames.dated(if (mime?.startsWith("video/") == true) "Video" else if (mime?.startsWith("image/") == true) "Photo" else "File", taken, ext)
    }

    /** Fills `buf` unless the stream ends first (InputStream.readNBytes is API 33+). */
    private fun readChunk(input: java.io.InputStream, buf: ByteArray): Int {
        var n = 0
        while (n < buf.size) {
            val r = input.read(buf, n, buf.size - n)
            if (r < 0) break
            n += r
        }
        return n
    }
}
