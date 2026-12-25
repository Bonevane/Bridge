package com.bonevane.bridge

import java.io.DataInputStream
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream

/**
 * Clicks and scrolling for an app in its own window.
 *
 * scrcpy may film the app's screen through a mirror of its own (see ScreenDoor
 * for when it doesn't), and then sends clicks to that mirror. The mirror sleeps
 * whenever the phone does, and swallows them. So the helper picks them out of the computer's messages and hands them
 * to the process that owns the app's screen (AppScreen), which delivers them
 * there. Everything else (keys, text, clipboard…) goes on to scrcpy as it came.
 */
internal object AppInput {
    private const val TOUCH = 2
    private const val SCROLL = 3
    private const val MOUSE = -1L
    private const val HOVER_MOVE = 7

    /**
     * Relays [from] to [scrcpy] until it ends, giving clicks to [deliver] as a
     * line of text: "T <action> <mouse 0|1> <x> <y> <width> <height> <pressure>" or
     * "S <x> <y> <width> <height> <horizontal> <vertical>". Sizes are the video's.
     */
    fun relay(from: InputStream, scrcpy: OutputStream, deliver: (String) -> Unit) {
        val input = DataInputStream(from.buffered(64 * 1024))
        try {
            while (true) {
                val type = input.read()
                if (type < 0) return
                when (type) {
                    TOUCH -> {
                        val action = input.readUnsignedByte()
                        val pointer = input.readLong()
                        val at = position(input)
                        val pressure = input.readUnsignedShort() / 65535f
                        input.readInt(); input.readInt()                 // buttons
                        val mouse = pointer == MOUSE && action == HOVER_MOVE
                        deliver("T $action ${if (mouse) 1 else 0} $at $pressure")
                    }
                    SCROLL -> {
                        val at = position(input)
                        val h = input.readShort() / 32768f * 16
                        val v = input.readShort() / 32768f * 16
                        input.readInt()
                        deliver("S $at $h $v")
                    }
                    else -> {
                        val length = lengthOf(type, input)
                        if (length == null) {
                            // Unknown (a newer computer): can't tell where it ends, so scrcpy gets the rest as it is.
                            scrcpy.write(type); scrcpy.flush()
                            val buf = ByteArray(16 * 1024)
                            while (true) { val n = input.read(buf); if (n < 0) return; scrcpy.write(buf, 0, n); scrcpy.flush() }
                        }
                        val (head, rest) = length
                        val message = ByteArray(1 + head.size + rest)
                        message[0] = type.toByte()
                        head.copyInto(message, 1)
                        input.readFully(message, 1 + head.size, rest)
                        scrcpy.write(message); scrcpy.flush()
                    }
                }
            }
        } catch (_: EOFException) { /* the computer hung up */ }
    }

    private fun position(i: DataInputStream) = "${i.readInt()} ${i.readInt()} ${i.readUnsignedShort()} ${i.readUnsignedShort()}"

    /** The bytes read to find out how long a message is, and how many follow. Null: unknown. (scrcpy 5.2) */
    private fun lengthOf(type: Int, input: DataInputStream): Pair<ByteArray, Int>? {
        fun counted(before: Int, digits: Int): Pair<ByteArray, Int> {
            val head = ByteArray(before + digits).also(input::readFully)
            var n = 0L
            for (k in before until before + digits) n = n * 256 + (head[k].toInt() and 0xff)
            if (n > 1 shl 20) throw java.io.IOException("a message of $n bytes")
            return head to n.toInt()
        }
        val none = ByteArray(0)
        return when (type) {
            0 -> none to 13                       // key
            1 -> counted(0, 4)                    // text
            4, 8, 10 -> none to 1                 // back, get clipboard, screen power
            5, 6, 7, 11, 15, 17 -> none to 0      // panels, rotate, keyboard settings, new key frame
            9 -> counted(9, 4)                    // clipboard text
            16 -> counted(0, 1)                   // open an app
            100 -> none to 4                      // Bridge's own: a new video bit rate (scrcpy-server.patch)
            else -> null
        }
    }
}
