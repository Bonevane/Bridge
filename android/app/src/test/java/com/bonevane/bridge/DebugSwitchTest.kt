package com.bonevane.bridge

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The helper runs as the shell, so what it may be asked to change stays this short. */
class DebugSwitchTest {
    @Test fun debuggingSwitches() {
        assertTrue(DebugSwitch.isAllowed("adb_enabled", "1"))
        assertTrue(DebugSwitch.isAllowed("adb_wifi_enabled", "0"))
        assertTrue(DebugSwitch.isAllowed("adb_allowed_connection_time", "604800000"))
    }

    @Test fun nothingElse() {
        assertFalse(DebugSwitch.isAllowed("adb_enabled", "2"))
        assertFalse(DebugSwitch.isAllowed("adb_enabled", "1;reboot"))
        assertFalse(DebugSwitch.isAllowed("adb_allowed_connection_time", "-1"))
        assertFalse(DebugSwitch.isAllowed("package_verifier_enable", "0"))
    }
}
