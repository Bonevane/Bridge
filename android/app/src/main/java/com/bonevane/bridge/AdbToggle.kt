package com.bonevane.bridge

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log

/**
 * Turns USB debugging on and off from inside the app.
 *
 * Writing `adb_enabled` needs WRITE_SECURE_SETTINGS, which an ordinary app can't
 * request. But the shell user can hand it to us once (`pm grant`), and the grant
 * survives reboots. That is how the app can bring adbd back after a banking app
 * made you turn debugging off, without a cable or Wi-Fi (adbd keeps its TCP port).
 */
object AdbToggle {
    private const val TAG = "Bridge"

    /**
     * The maker's second switch (see [Brand.debuggingStep]). Without it the
     * computer can't grant us anything, so the grant proves it's right. Only
     * Xiaomi's can be read before that.
     */
    fun secondSwitchOn(ctx: Context): Boolean = isGranted(ctx) || prop("persist.security.adbinput") == "1"

    fun isGranted(ctx: Context): Boolean =
        ctx.checkSelfPermission(android.Manifest.permission.WRITE_SECURE_SETTINGS) ==
            android.content.pm.PackageManager.PERMISSION_GRANTED

    /**
     * Whether USB debugging is on. Not read from the setting: since Android 17
     * the settings provider reports `adb_enabled` as 0 to apps even when it is
     * 1. Of the getprop signals, `sys.usb.config` keeps saying "adb" after
     * debugging is turned off (probed on a Pixel 9 Pro), so it's useless;
     * adbd's own service state flips correctly, and the persisted USB config
     * clears when debugging is turned off.
     */
    fun isEnabled(ctx: Context): Boolean {
        val adbd = prop("init.svc.adbd")
        if (adbd.isNotEmpty()) return adbd == "running"
        return prop("persist.sys.usb.config").split(',').contains("adb")
    }

    private fun prop(name: String): String = runCatching {
        ProcessBuilder("getprop", name).start().inputStream.bufferedReader().readText().trim()
    }.getOrDefault("")

    fun set(ctx: Context, enabled: Boolean): Boolean {
        val ok = runCatching {
            DebugSwitch.put(ctx, DebugSwitch.USB, if (enabled) 1 else 0); true
        }.getOrElse { Log.e(TAG, "adb_enabled write failed", it); false }
        Log.i(TAG, "adb_enabled=${if (enabled) 1 else 0} ok=$ok")
        TunnelState.log("USB debugging ${if (enabled) "on" else "off"}: ${if (ok) "ok" else "FAILED"}")
        return ok
    }
}
