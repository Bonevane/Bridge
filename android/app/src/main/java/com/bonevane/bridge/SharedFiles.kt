package com.bonevane.bridge

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.widget.Toast
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap

/**
 * Files shared to Bridge from any app ("Share › Bridge"), waiting for a computer.
 *
 * The phone can't call a computer, so it tells it over Bluetooth that something
 * is waiting; the computer then opens the tunnel and collects it here with
 * three commands (each a stream starting "SHAR"):
 *
 *   SHAR LIST\t<computer>          "OK", then "<id>\t<size>\t<name>" lines, then an empty line
 *   SHAR GET\t<id>\t<offset>       "OK <size>\t0\t<offset>", then the bytes from there
 *   SHAR DONE\t<id>                it's saved: forget it
 *
 * The app serves these itself, so sharing works with USB debugging off.
 * Reading another app's file needs the permission that came with the share,
 * which lasts as long as [TunnelService] runs; so this list lives in memory.
 */
object SharedFiles {
    private class Item(val id: String, val uri: Uri, val name: String, val size: Long, val target: String?)

    private val items = ConcurrentHashMap<String, Item>()
    private val order = java.util.concurrent.atomic.AtomicInteger(0)
    private val main = Handler(Looper.getMainLooper())

    /** Not the ones meant for another computer: this one would ask for them again and again. */
    fun countFor(computer: String?): Int = forComputer(computer).size

    fun urisIn(intent: Intent): List<Uri> {
        val out = LinkedHashSet<Uri>()
        intent.clipData?.let { c -> for (i in 0 until c.itemCount) c.getItemAt(i).uri?.let(out::add) }
        @Suppress("DEPRECATION")
        when (intent.action) {
            Intent.ACTION_SEND -> intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let(out::add)
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let(out::addAll)
        }
        // Only what another app hands over through its own provider. A file://
        // path would be read as Bridge, and could name Bridge's private files.
        return out.filter { it.scheme == "content" && it.authority?.startsWith("com.bonevane.bridge") != true }
    }

    /** Blocking (asks the other app about each file). Returns how many can be sent. */
    fun add(ctx: Context, uris: List<Uri>, target: String?): Int {
        var added = 0
        for (uri in uris.take(500)) {
            runCatching {
                var name = ""
                var size = -1L
                ctx.contentResolver.query(uri, null, null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        c.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let { name = c.getString(it).orEmpty() }
                        c.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 && !c.isNull(it) }?.let { size = c.getLong(it) }
                    }
                }
                // The real length if it's an ordinary file; some apps report a wrong one.
                ctx.contentResolver.openFileDescriptor(uri, "r")?.use { if (it.statSize >= 0) size = it.statSize }
                if (size < 0) error("no size")
                if (name.isBlank()) {
                    val ext = android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(ctx.contentResolver.getType(uri))
                    name = "shared-file" + (ext?.let { ".$it" } ?: "")
                }
                name = name.replace(Regex("[\\p{Cntrl}/\\\\]"), "_").take(200)
                val id = "%06d".format(order.incrementAndGet()) + Pairing.nonce().take(16)
                items[id] = Item(id, uri, name, size, target)
                added++
            }.onFailure { TunnelState.log("Share: couldn't read a file (${it.message})") }
        }
        return added
    }

    private fun forComputer(name: String?) = items.values.filter { it.target == null || name == null || it.target == name }.sortedBy { it.id }

    /** "3\t48211034\tIMG_1.jpg": what waits for [computer], or null if nothing. */
    fun announcement(computer: String?): String? {
        val waiting = forComputer(computer).ifEmpty { return null }
        return "${waiting.size}\t${waiting.sumOf { it.size }}\t${waiting.first().name}"
    }

    fun serve(ctx: Context, client: Socket) {
        val input = client.getInputStream()
        val out = client.getOutputStream()
        val bytes = java.io.ByteArrayOutputStream()
        while (bytes.size() < 4096) { val c = input.read(); if (c < 0 || c == '\n'.code) break; bytes.write(c) }
        val f = bytes.toString("UTF-8").trim().split('\t')
        fun reply(s: String) { out.write("$s\n".toByteArray()); out.flush() }
        when (f[0]) {
            "LIST" -> reply("OK\n" + forComputer(f.getOrNull(1)).joinToString("") { "${it.id}\t${it.size}\t${it.name}\n" })
            "GET" -> {
                val item = items[f.getOrNull(1).orEmpty()] ?: return reply("ERR no longer shared")
                val from = (f.getOrNull(2)?.toLongOrNull() ?: 0).takeIf { it in 0..item.size } ?: 0
                val source = runCatching { ctx.contentResolver.openInputStream(item.uri)!! }
                    .getOrElse { items.remove(item.id); return reply("ERR the other app withdrew the file") }
                source.use { src ->
                    var skip = from
                    val buf = ByteArray(128 * 1024)
                    while (skip > 0) {
                        val n = src.skip(skip)
                        if (n > 0) { skip -= n; continue }
                        val r = src.read(buf, 0, minOf(buf.size.toLong(), skip).toInt())
                        if (r < 0) return reply("ERR the file got shorter")
                        skip -= r
                    }
                    reply("OK ${item.size}\t0\t$from")
                    var left = item.size - from
                    while (left > 0) {
                        val r = src.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                        if (r < 0) break
                        out.write(buf, 0, r); left -= r
                    }
                    out.flush()
                }
            }
            "DONE" -> {
                val item = items.remove(f.getOrNull(1).orEmpty())
                reply("OK")
                if (item != null) {
                    TunnelState.log("Shared file collected: ${item.size} bytes")
                    if (items.isEmpty()) main.post { Toast.makeText(ctx, "Sent to your computer", Toast.LENGTH_SHORT).show() }
                }
            }
            else -> reply("ERR unknown command")
        }
    }
}
