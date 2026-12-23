package com.bonevane.bridge

/**
 * A copied picture on its way over Bluetooth, cut into messages small enough
 * for a notification to slip in between:
 *
 *   <picture> <part> <parts> <mime>\n<bytes>
 *
 * The computers have the same (BluetoothLink.swift, protocol.rs).
 */
class PictureParts {
    private var id = ""
    private var parts = emptyArray<ByteArray?>()

    /** Adds one part; returns the type and the picture when it was the last one missing. */
    fun add(message: ByteArray): Pair<String, ByteArray>? {
        val line = message.indexOf('\n'.code.toByte())
        if (line !in 0..100) return null
        val head = String(message, 0, line).split(' ')
        val part = head.getOrNull(1)?.toIntOrNull() ?: return null
        val count = head.getOrNull(2)?.toIntOrNull()?.takeIf { it in 1..MAX_PARTS } ?: return null
        val mime = head.getOrNull(3) ?: return null
        if (part !in 0 until count) return null
        if (head[0] != id || parts.size != count) { id = head[0]; parts = arrayOfNulls(count) }
        parts[part] = message.copyOfRange(line + 1, message.size)
        if (parts.any { it == null }) return null
        val whole = java.io.ByteArrayOutputStream().apply { parts.forEach { write(it!!) } }.toByteArray()
        id = ""; parts = emptyArray()
        return mime to whole
    }

    companion object {
        private const val PART = 6_000
        private const val MAX_PARTS = 200

        fun split(mime: String, bytes: ByteArray): List<ByteArray> {
            val id = java.lang.Long.toString(System.nanoTime(), 36)
            val count = (bytes.size + PART - 1) / PART
            return (0 until count).map { i ->
                "$id $i $count $mime\n".toByteArray() + bytes.copyOfRange(i * PART, minOf(bytes.size, (i + 1) * PART))
            }
        }
    }
}
