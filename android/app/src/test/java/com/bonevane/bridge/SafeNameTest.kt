package com.bonevane.bridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SafeNameTest {
    @Test fun ordinaryNamesStay() {
        for (n in listOf("photo.jpg", "émoji 😀.txt", "漢字", ".hidden", "a.tar.gz")) assertEquals(n, SafeName.of(n))
    }
    @Test fun forbiddenCharacters() = assertEquals("Trip_ 1/a_b_.jpg", SafeName.ofPath("Trip: 1/a?b*.jpg"))
    @Test fun longNamesKeepTheirEnding() {
        for (n in listOf("n".repeat(300) + ".txt", "漢".repeat(120) + ".jpeg", "😀".repeat(100))) {
            val s = SafeName.of(n)
            assertTrue(s.toByteArray().size in 230..240)
            assertEquals(n.substringAfterLast('.', ""), s.substringAfterLast('.', ""))
            assertTrue('\uFFFD' !in String(s.toByteArray()) && '?' !in String(s.toByteArray(Charsets.UTF_8)))
        }
    }
}
