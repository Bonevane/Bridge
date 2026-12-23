package com.bonevane.bridge

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream

class AppInputTest {
    private fun bytes(f: DataOutputStream.() -> Unit) = ByteArrayOutputStream().also { DataOutputStream(it).f() }.toByteArray()
    private fun run(input: ByteArray): Pair<ByteArray, List<String>> {
        val out = ByteArrayOutputStream(); val taps = mutableListOf<String>()
        AppInput.relay(ByteArrayInputStream(input), out) { taps += it }
        return out.toByteArray() to taps
    }
    private val tap = bytes { write(2); write(0); writeLong(-2); writeInt(10); writeInt(20); writeShort(720); writeShort(1280); writeShort(0xffff); writeInt(1); writeInt(1) }
    private val hover = bytes { write(2); write(7); writeLong(-1); writeInt(1); writeInt(2); writeShort(720); writeShort(1280); writeShort(0); writeInt(0); writeInt(0) }
    private val scroll = bytes { write(3); writeInt(5); writeInt(6); writeShort(720); writeShort(1280); writeShort(0); writeShort(-2048); writeInt(0) }
    private val others = listOf(
        bytes { write(0); write(0); writeInt(29); writeInt(0); writeInt(0) },
        bytes { write(1); writeInt(5); write("héy2".toByteArray()) },
        bytes { write(4); write(0) }, bytes { write(8); write(0) }, bytes { write(10); write(1) }, bytes { write(11) },
        bytes { write(9); writeLong(0); write(1); writeInt(3); write("\u0002\u0003a".toByteArray()) },
        bytes { write(16); write(3); write("a.b".toByteArray()) })

    @Test fun clicksArePickedOutAndTheRestGoesOn() {
        val (out, taps) = run(others.fold(tap) { all, m -> all + m + tap } + hover + scroll)
        assertArrayEquals(others.reduce { a, b -> a + b }, out)
        assertEquals(others.size + 1, taps.count { it == "T 0 0 10 20 720 1280 1.0" })
        assertEquals(listOf("T 7 1 1 2 720 1280 0.0", "S 5 6 720 1280 0.0 -1.0"), taps.takeLast(2))
    }
    @Test fun unknownMessagesGoOnUntouched() {
        val strange = bytes { write(99) } + tap
        assertArrayEquals(strange, run(strange).first)
    }
    @Test fun cutOffInTheMiddle() = assertEquals(emptyList<String>(), run(tap.copyOf(12)).second)
}
