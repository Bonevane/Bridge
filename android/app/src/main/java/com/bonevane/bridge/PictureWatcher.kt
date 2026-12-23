package com.bonevane.bridge

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.ByteArrayOutputStream
import java.net.Socket
import java.net.SocketTimeoutException

/**
 * Makes a picture copied on the phone reach a nearby computer by itself, as
 * [ClipboardWatcher] does for text: the helper reads it (IMGR), and Bluetooth
 * carries it, made small enough to take seconds. While a phone or app window is
 * open the computer reads the full-size one itself, so this keeps out of it.
 */
class PictureWatcher(private val ble: () -> BleLink?) {
    @Volatile private var active = false
    @Volatile private var socket: Socket? = null

    fun start() {
        active = true
        Thread({
            while (active) {
                if (wanted()) runCatching { watch() }
                runCatching { Thread.sleep(5_000) }
            }
        }, "picture-watcher").apply { isDaemon = true; start() }
    }

    fun stop() {
        active = false
        runCatching { socket?.close() }
    }

    private fun wanted() = ble()?.wantsPictures == true

    private fun watch() {
        val (s, _) = DaemonManager.open(timeoutMs = 60_000, connectMs = 1000) ?: return
        socket = s
        s.use {
            val input = java.io.DataInputStream(s.getInputStream())
            s.getOutputStream().apply { write("IMGR\n".toByteArray()); flush() }
            if (DaemonManager.readLine(input) != "OK") return
            while (active && wanted()) {
                val head = try { DaemonManager.readLine(input) ?: return } catch (_: SocketTimeoutException) { continue }
                val size = head.substringBefore(' ').toIntOrNull()?.takeIf { it in 1..40_000_000 } ?: return
                val bytes = ByteArray(size).also { input.readFully(it) }
                if (TunnelState.mirroring || !wanted()) continue
                val (mime, small) = smaller(head.substringAfter(' ').trim(), bytes) ?: continue
                ble()?.sendPicture(mime, small)
            }
        }
    }

    companion object {
        /** As it is when it's light already; else as a WebP that is (a good quarter smaller than a JPEG). */
        fun smaller(mime: String, bytes: ByteArray): Pair<String, ByteArray>? {
            if (bytes.size <= LIGHT) return mime to bytes
            var picture = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return null
            for ((side, quality) in listOf(1600 to 80, 1600 to 60, 1280 to 55, 1000 to 50)) {
                val scale = side.toFloat() / maxOf(picture.width, picture.height)
                if (scale < 1) picture = Bitmap.createScaledBitmap(picture, (picture.width * scale).toInt().coerceAtLeast(1),
                    (picture.height * scale).toInt().coerceAtLeast(1), true)
                val out = ByteArrayOutputStream()
                picture.compress(Bitmap.CompressFormat.WEBP_LOSSY, quality, out)
                if (out.size() <= LIGHT || side == 1000) return "image/webp" to out.toByteArray()
            }
            return null
        }
        private const val LIGHT = 60_000
    }
}
