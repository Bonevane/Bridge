package com.bonevane.bridge

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.MatrixCursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.net.Socket

/**
 * A picture copied on the computer, put on the phone's clipboard:
 *
 *   IMGS <size> <mime>     then the bytes; "OK" once it can be pasted
 *
 * Android's clipboard holds a link to a picture rather than the picture, so the
 * last one lives in Bridge's cache and is handed out by [ClipImageProvider].
 * The other direction (IMGR) is the helper's: see Daemon.clipImages.
 */
object ClipImage {
    /** Marks our own clip, so the helper doesn't send it straight back. */
    const val LABEL = "Bridge image"
    private const val MAX = 25L * 1024 * 1024

    fun dir(ctx: Context) = File(ctx.cacheDir, "clip").apply { mkdirs() }

    fun serve(ctx: Context, client: Socket) {
        val input = client.getInputStream()
        val sb = StringBuilder()
        while (sb.length < 200) { val c = input.read(); if (c < 0 || c == '\n'.code) break; sb.append(c.toChar()) }
        fun reply(s: String) { client.getOutputStream().apply { write("$s\n".toByteArray()); flush() } }
        val size = sb.trim().split(' ').getOrNull(0)?.toLongOrNull() ?: return reply("ERR bad size")
        val ext = when (sb.trim().split(' ').getOrNull(1)) { "image/png" -> "png"; "image/jpeg" -> "jpg"; else -> return reply("ERR not a picture") }
        if (size !in 1..MAX) return reply("ERR too big")
        val file = newFile(ctx, ext)
        file.outputStream().use { out ->
            val buf = ByteArray(64 * 1024)
            var left = size
            while (left > 0) {
                val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                if (r < 0) { file.delete(); return }
                out.write(buf, 0, r); left -= r
            }
        }
        reply(copy(ctx, file)?.let { "ERR $it" } ?: "OK")
    }

    /** A picture that came over Bluetooth. Returns what went wrong, or null. Blocking. */
    fun put(ctx: Context, mime: String, bytes: ByteArray): String? {
        if (mime == "image/png" || mime == "image/jpeg") {
            return copy(ctx, newFile(ctx, if (mime == "image/png") "png" else "jpg").apply { writeBytes(bytes) })
        }
        // HEIC: half the size for the trip, but not every app can paste it.
        val picture = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return "this phone can't read it ($mime)"
        val see = picture.hasAlpha()
        val file = newFile(ctx, if (see) "png" else "jpg")
        file.outputStream().use { picture.compress(if (see) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 92, it) }
        return copy(ctx, file)
    }

    /** What was put last, for passing on. */
    fun last(ctx: Context): Pair<String, ByteArray>? = dir(ctx).listFiles()?.maxByOrNull { it.lastModified() }
        ?.let { (if (it.extension == "png") "image/png" else "image/jpeg") to it.readBytes() }

    private fun newFile(ctx: Context, ext: String) = File(dir(ctx), Pairing.nonce().take(16) + "." + ext)

    /** Puts [file] on the clipboard. */
    private fun copy(ctx: Context, file: File): String? {
        dir(ctx).listFiles()?.filter { it != file }?.forEach { it.delete() }     // one clipboard, one picture
        val uri = Uri.parse("content://com.bonevane.bridge.clip/${file.name}")
        val done = java.util.concurrent.CountDownLatch(1)
        var problem: String? = null
        android.os.Handler(android.os.Looper.getMainLooper()).post {
            runCatching {
                ctx.getSystemService(ClipboardManager::class.java)
                    .setPrimaryClip(ClipData.newUri(ctx.contentResolver, LABEL, uri))
            }.onFailure { problem = it.message ?: "refused" }
            done.countDown()
        }
        done.await(5, java.util.concurrent.TimeUnit.SECONDS)
        return problem
    }
}

/** Read-only, not exported: Android lets in only the app you paste into. */
class ClipImageProvider : ContentProvider() {
    private fun file(uri: Uri): File? {
        val name = uri.lastPathSegment ?: return null
        if (!Regex("[0-9a-zA-Z]+\\.(png|jpg)").matches(name)) return null
        return File(ClipImage.dir(context!!), name).takeIf { it.isFile }
    }

    override fun onCreate() = true
    override fun getType(uri: Uri) = if (uri.path?.endsWith(".png") == true) "image/png" else "image/jpeg"
    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("read only")
        return ParcelFileDescriptor.open(file(uri) ?: throw java.io.FileNotFoundException(), ParcelFileDescriptor.MODE_READ_ONLY)
    }
    override fun query(uri: Uri, projection: Array<String>?, s: String?, a: Array<String>?, o: String?): MatrixCursor {
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val f = file(uri)
        return MatrixCursor(columns).apply {
            if (f != null) addRow(columns.map {
                when (it) { OpenableColumns.DISPLAY_NAME -> "image." + f.extension; OpenableColumns.SIZE -> f.length(); else -> null }
            })
        }
    }
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun update(uri: Uri, values: ContentValues?, s: String?, a: Array<String>?) = 0
    override fun delete(uri: Uri, s: String?, a: Array<String>?) = 0
}
