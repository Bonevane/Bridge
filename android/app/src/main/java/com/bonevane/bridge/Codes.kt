package com.bonevane.bridge

import android.content.Context

/**
 * Authenticator codes for the computers, gated on "Share codes with
 * computers". The helper does the reading (Daemon.authCodes); this keeps one
 * read per 30-second window, so two computers asking at once, or a computer
 * asking twice, opens Authenticator only once.
 *
 * The answer is text, the same over Bluetooth and the tunnel:
 *   "ok <phone's unix ms>" then one "<account>\t<code>" line per account, or
 *   "err <why>": off | helper | noapp | nocodes | failed
 * The phone's clock comes along so the computers can count down each code's
 * remaining seconds without trusting their own clock to agree.
 */
object Codes {
    private var cached: Pair<Long, String>? = null

    @Synchronized
    fun authenticator(ctx: Context, who: String): String {
        if (!Prefs.shareCodes(ctx)) return "err off"
        val slot = System.currentTimeMillis() / 30_000
        cached?.takeIf { it.first == slot }?.let { return it.second }
        if (!DaemonManager.isDaemonAlive()) return "err helper"
        val lines = DaemonManager.call("AUTHCODES", timeoutMs = 40_000) ?: return "err helper"
        val first = lines.firstOrNull() ?: return "err helper"
        if (!first.startsWith("OK ")) {
            val why = first.removePrefix("ERR ").trim()
            TunnelState.log("Couldn't read Authenticator for $who: $why")
            return "err " + if (why == "noapp" || why == "nocodes") why else "failed"
        }
        val answer = "ok " + first.removePrefix("OK ").trim() + "\n" + lines.drop(1).joinToString("\n")
        TunnelState.log("Read ${lines.size - 1} Authenticator codes for $who")
        // Only reuse it within the same window it was read in.
        val readSlot = (first.removePrefix("OK ").trim().toLongOrNull() ?: 0) / 30_000
        cached = readSlot to answer
        return answer
    }

    /** Forget the last read: "Share codes" was switched off. */
    @Synchronized fun forget() { cached = null }
}
