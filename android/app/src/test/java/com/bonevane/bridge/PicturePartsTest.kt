package com.bonevane.bridge

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PicturePartsTest {
    private val picture = ByteArray(20_001) { (it * 7).toByte() }

    @Test fun `comes back whole, also out of order`() {
        val parts = PictureParts.split("image/png", picture)
        assertEquals(4, parts.size)
        val into = PictureParts()
        assertNull(into.add(parts[2])); assertNull(into.add(parts[0])); assertNull(into.add(parts[3]))
        val (mime, bytes) = into.add(parts[1])!!
        assertEquals("image/png", mime); assertArrayEquals(picture, bytes)
    }

    @Test fun `a newer picture replaces an unfinished one, and nonsense is ignored`() {
        val into = PictureParts()
        into.add(PictureParts.split("image/png", picture)[0])
        assertNull(into.add("x".toByteArray())); assertNull(into.add("a 5 2 image/png\nAAAA".toByteArray())); assertNull(into.add("a 0 99999 image/png\nAAAA".toByteArray()))
        assertArrayEquals(byteArrayOf(1, 2, 3), into.add(PictureParts.split("image/jpeg", byteArrayOf(1, 2, 3))[0])!!.second)
    }
}
