package com.bonevane.bridge

import org.junit.Assert.assertEquals
import org.junit.Test

class ReportTest {
    @Test fun onlySecureAddresses() {
        assertEquals(listOf("https://new.example/report", "https://old.example/report"),
            Report.readAddresses("# moved\nhttps://new.example/report\n\nhttp://plain.example/report\n https://old.example/report \n"))
    }

    @Test fun leavesOutKeysAndAddresses() {
        val key = "0123456789abcdef".repeat(4)
        assertEquals("ticket endpoint… key … from (email) on port 45813",
            Report.tidy("ticket endpointabc123def456ghi789jkl012 key $key from someone@example.com on port 45813"))
    }
}
