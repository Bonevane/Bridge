package com.bonevane.bridge

import android.app.KeyguardManager
import android.content.Context
import java.util.concurrent.ConcurrentHashMap

/**
 * An app opened on a screen of its own shows without the phone's PIN, even
 * while the phone is locked, where mirroring stops at the lock screen. So a
 * computer may only open one while the phone is unlocked, unless "Open apps
 * while locked" is on.
 *
 * A window that's already open stays when the phone locks (it does so by itself
 * after a minute or so), and may start again after a dropped connection.
 */
object LockGate {
    private const val GRACE_MS = 150_000L                    // computers retry for two minutes
    private val open = ConcurrentHashMap<String, Int>()
    private val lastSeen = ConcurrentHashMap<String, Long>()

    fun mayOpen(ctx: Context, app: String): Boolean {
        if (!ctx.getSystemService(KeyguardManager::class.java).isDeviceLocked) return true
        val seen = lastSeen[app]
        val why = when {
            Prefs.appsWhileLocked(ctx) -> "\"Open apps while locked\" is on"
            (open[app] ?: 0) > 0 -> "it's open already"
            seen != null && android.os.SystemClock.elapsedRealtime() - seen < GRACE_MS -> "its connection just dropped"
            else -> null
        }
        TunnelState.log(if (why != null) "opening $app on the locked phone: $why" else "refused to open $app: the phone is locked")
        return why != null
    }

    fun opened(app: String) { open.merge(app, 1, Int::plus) }
    /** Closed on purpose: opening it again needs an unlocked phone like any other. */
    fun forget(app: String) {
        // Its stream may still be winding down, and would count as "just dropped" after this.
        for (i in 0 until 30) { if ((open[app] ?: 0) <= 0) break; Thread.sleep(100) }
        if ((open[app] ?: 0) <= 0) lastSeen.remove(app)
    }
    fun forgetClosed() = lastSeen.keys.toList().forEach(::forget)

    fun closed(app: String) {
        open.merge(app, -1, Int::plus)
        lastSeen[app] = android.os.SystemClock.elapsedRealtime()
    }
}
