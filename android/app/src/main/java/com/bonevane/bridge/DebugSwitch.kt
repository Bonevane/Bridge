package com.bonevane.bridge

import android.content.Context
import android.provider.Settings

/**
 * Writes Android's debugging settings, the ones Bridge needs to start its
 * helper without a cable.
 *
 * WRITE_SECURE_SETTINGS, which setup gives us, is enough up to the normal
 * Android 17. Its beta builds refuse all the same: they want MANAGE_DEBUGGING,
 * which no app can get but the shell has. So when Android refuses us, the
 * helper (which is the shell) does it. With no helper running there's nobody
 * left to ask, and you have to switch wireless debugging on by hand;
 * [WifiBootstrap] takes it from there, and [Health] says so.
 */
object DebugSwitch {
    const val USB = "adb_enabled"
    const val WIFI = "adb_wifi_enabled"
    const val KEY_LIFETIME = "adb_allowed_connection_time"

    /** What the helper may be asked to change, and to what. */
    fun isAllowed(key: String, value: String): Boolean = when (key) {
        USB, WIFI -> value == "0" || value == "1"
        KEY_LIFETIME -> value.toLongOrNull()?.let { it >= 0 } == true
        else -> false
    }

    /** Android wants this done by hand. The computers show the message as it is. */
    class Refused : Exception(
        "Android doesn't let Bridge turn on Wireless debugging on this phone. " +
        "Turn it on in the phone's Developer options, then try again.")

    /**
     * Whether Android refuses us, asked with a change that changes nothing. Only
     * while a helper answers: then USB debugging is on for certain.
     */
    fun refuses(ctx: Context): Boolean = try {
        Settings.Global.putString(ctx.contentResolver, USB, "1")
        false
    } catch (e: SecurityException) {
        AdbToggle.isGranted(ctx)
    }

    /** On a thread of its own: some callers are on the main one, which may not use sockets. */
    private fun askHelper(command: String): Boolean {
        var done = false
        Thread { done = DaemonManager.call(command)?.firstOrNull()?.startsWith("OK") == true }.apply { start(); join(5_000) }
        return done
    }

    /** Blocking (it may have to ask the helper). Throws [Refused], or what else went wrong. */
    fun put(ctx: Context, key: String, value: Long) {
        try {
            Settings.Global.putString(ctx.contentResolver, key, value.toString())
            Prefs.setDebugRefused(ctx, false)
        } catch (e: SecurityException) {
            // Without the permission from setup it's a different problem, with its own message.
            if (!AdbToggle.isGranted(ctx)) throw e
            if (!Prefs.debugRefused(ctx)) TunnelState.log("Android refused to change $key; leaving that to the helper from now on")
            Prefs.setDebugRefused(ctx, true)
            if (!askHelper("SETTING $key $value")) throw Refused()
        }
    }
}
