package com.bonevane.bridge

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Binder

/**
 * Lets the Mac app read the ticket over USB:
 *
 *   adb shell content query --uri content://com.bonevane.bridge.ticket/ticket
 *
 * Only adb shell (uid 2000) or root may read it; every other app is refused.
 */
class TicketProvider : ContentProvider() {

    override fun onCreate(): Boolean {
        // Providers are created before anything else in the process, so this is
        // the earliest place to keep an application context for the objects
        // that have none of their own (DaemonManager, the daemon probes).
        context?.let { AppContext.value = it.applicationContext }
        return true
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor {
        val caller = Binder.getCallingUid()
        if (caller != SHELL_UID && caller != ROOT_UID) {
            throw SecurityException("Only adb shell can read the Bridge ticket")
        }
        val ctx = context ?: throw IllegalStateException("No context")
        val ticket = TunnelState.ticket ?: Prefs.ticket(ctx) ?: ""
        // The pairing secret travels the same shell-only road as the ticket.
        // daemon=1 only if the helper answers *with this secret*: a leftover
        // helper from an older install holds the port but is useless to us.
        val daemon = DaemonManager.probe() != null
        return MatrixCursor(arrayOf("ticket", "ready", "status", "secret", "keyOk", "daemon", "keyAsk", "bt")).apply {
            addRow(arrayOf<Any>(ticket, if (TunnelState.ready) 1 else 0, TunnelState.status,
                                // A key adbd has since refused is not OK: reporting it as
                                // trusted made Set up over USB skip re-approving it.
                                // Nor is one that has probably lapsed unnoticed: re-approving
                                // a key adbd still trusts is silent, so erring this way is free.
                                Prefs.pairSecret(ctx), if (Prefs.adbKeyAuthorized(ctx) && !Prefs.keyLost(ctx) &&
                                    (KeyKeeper.expiresAt(ctx) ?: Long.MAX_VALUE) > System.currentTimeMillis()) 1 else 0,
                                if (daemon) 1 else 0, TunnelState.keyAsk,
                                if (bluetoothIsOn(ctx)) 1 else 0))
        }
    }

    /**
     * `adb shell content call --uri content://com.bonevane.bridge.ticket --method arm`:
     * lets the main screen obey Set Up Over USB's START, NEARBY and AUTHORIZE
     * for the next 10 minutes. Shell only, like the ticket itself.
     */
    override fun call(method: String, arg: String?, extras: android.os.Bundle?): android.os.Bundle? {
        val caller = Binder.getCallingUid()
        if (caller != SHELL_UID && caller != ROOT_UID) throw SecurityException("Only adb shell may call Bridge")
        val ctx = context ?: return null
        return when (method) {
            "arm" -> {
                Prefs.setShellArmedUntil(ctx, System.currentTimeMillis() + 10 * 60_000)
                android.os.Bundle().apply { putString("result", "armed") }
            }
            // Between an app's screen and its video, both the helper's (see ScreenDoor).
            "screen-put" -> { extras?.getBinder("door")?.let { ScreenDoor.put(arg.orEmpty(), it) }; android.os.Bundle() }
            "screen-get" -> android.os.Bundle().apply { putBinder("door", ScreenDoor.get(arg.orEmpty())) }
            else -> null
        }
    }

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(
        uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?
    ): Int = 0

    private companion object {
        const val SHELL_UID = 2000
        const val ROOT_UID = 0
    }
}
