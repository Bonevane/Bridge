package com.bonevane.bridge

import android.content.Context
import java.security.SecureRandom

/** Small wrapper around SharedPreferences (private to this app). */
object Prefs {
    private fun prefs(ctx: Context) = ctx.getSharedPreferences("bridge", Context.MODE_PRIVATE)

    /**
     * The phone's permanent iroh identity: 32 random bytes as hex.
     * Passed to dumbpipe as IROH_SECRET, so the ticket survives restarts.
     */
    fun secret(ctx: Context): String {
        val p = prefs(ctx)
        p.getString("secret", null)?.let { return it }
        val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val hex = bytes.joinToString("") { "%02x".format(it) }
        p.edit().putString("secret", hex).apply()
        return hex
    }

    /**
     * The pairing secret: proves a Mac is one of yours. Every tunnel stream,
     * every connection to the helper, and the Bluetooth link must present it,
     * so a stranger who can reach a port (another app on this phone, another
     * process on the Mac, a nearby Bluetooth device) still gets nothing. The
     * Mac learns it over USB, or as the second word of a copied ticket.
     */
    fun pairSecret(ctx: Context): String {
        val p = prefs(ctx)
        p.getString("pairSecret", null)?.let { return it }
        val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val hex = bytes.joinToString("") { "%02x".format(it) }
        p.edit().putString("pairSecret", hex).apply()
        return hex
    }

    /**
     * Whether adbd on this phone trusts Bridge's own ADB key. Until it does,
     * the wireless-debugging bootstrap fails with CERTIFICATE_UNKNOWN, so Set
     * Up Over USB gets the key accepted first (see MainActivity.authorizeKey).
     */
    fun adbKeyAuthorized(ctx: Context): Boolean = prefs(ctx).getBoolean("adbKeyOk", false)
    fun setAdbKeyAuthorized(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("adbKeyOk", on).apply()

    // MARK: keeping Bridge's ADB key alive (see KeyKeeper)

    /** When adbd last accepted Bridge's key (epoch ms); 0 = not known yet. */
    fun keyUsedAt(ctx: Context): Long = prefs(ctx).getLong("keyUsedAt", 0)
    /** adbd refused the key outright (CERTIFICATE_UNKNOWN): only Set up over USB fixes it. */
    fun keyLost(ctx: Context): Boolean = prefs(ctx).getBoolean("keyLost", false)
    fun setKeyUsed(ctx: Context, at: Long) =
        prefs(ctx).edit().putLong("keyUsedAt", at).putBoolean("keyLost", false).apply()
    fun setKeyLost(ctx: Context) = prefs(ctx).edit().putBoolean("keyLost", true).apply()

    /** Wi-Fi networks where wireless debugging has worked, so a renewal never meets the "allow on this network?" prompt. */
    fun goodNetworks(ctx: Context): Set<String> = prefs(ctx).getStringSet("goodNets", emptySet()) ?: emptySet()
    fun addGoodNetwork(ctx: Context, net: String) =
        prefs(ctx).edit().putStringSet("goodNets", (goodNetworks(ctx) + net).toList().takeLast(20).toSet()).apply()
    fun removeGoodNetwork(ctx: Context, net: String) =
        prefs(ctx).edit().putStringSet("goodNets", goodNetworks(ctx) - net).apply()

    /** Last time a renewal was tried, so a failing one backs off instead of retrying every minute. */
    fun keyRenewTriedAt(ctx: Context): Long = prefs(ctx).getLong("keyRenewTriedAt", 0)
    fun setKeyRenewTriedAt(ctx: Context, at: Long) = prefs(ctx).edit().putLong("keyRenewTriedAt", at).apply()
    fun keyRenewFailures(ctx: Context): Int = prefs(ctx).getInt("keyRenewFailures", 0)
    fun setKeyRenewFailures(ctx: Context, n: Int) = prefs(ctx).edit().putInt("keyRenewFailures", n).apply()

    /** The opt-in: Bridge set Android's ADB timeout to "never". What it was before, to put back. */
    fun keyForever(ctx: Context): Boolean = prefs(ctx).getBoolean("keyForever", false)
    fun savedConnectionTime(ctx: Context): Long = prefs(ctx).getLong("savedConnTime", 0)
    fun setKeyForever(ctx: Context, on: Boolean, saved: Long) =
        prefs(ctx).edit().putBoolean("keyForever", on).putLong("savedConnTime", saved).apply()

    // MARK: updates (see Updater)

    fun updateChecks(ctx: Context): Boolean = prefs(ctx).getBoolean("updateChecks", true)
    fun setUpdateChecks(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("updateChecks", on).apply()
    fun updateCheckedAt(ctx: Context): Long = prefs(ctx).getLong("updateCheckedAt", 0)
    fun setUpdateCheckedAt(ctx: Context, at: Long) = prefs(ctx).edit().putLong("updateCheckedAt", at).apply()
    /** GitHub said "too many requests": don't ask again before this. */
    fun updateRetryAfter(ctx: Context): Long = prefs(ctx).getLong("updateRetryAfter", 0)
    fun setUpdateRetryAfter(ctx: Context, at: Long) = prefs(ctx).edit().putLong("updateRetryAfter", at).apply()
    /** The newest version already announced in a notification, so each is announced once. */
    fun updateAnnounced(ctx: Context): String = prefs(ctx).getString("updateAnnounced", "") ?: ""
    fun setUpdateAnnounced(ctx: Context, v: String) = prefs(ctx).edit().putString("updateAnnounced", v).apply()
    /** Set just before an update installs: bring the service back afterwards whatever "Start after reboot" says. */
    fun resumeAfterUpdate(ctx: Context): Boolean = prefs(ctx).getBoolean("resumeAfterUpdate", false)
    fun setResumeAfterUpdate(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("resumeAfterUpdate", on).commit()

    fun resetIdentity(ctx: Context) {
        // A new identity means new keys all round: the old secret went with the old ticket.
        prefs(ctx).edit().remove("secret").remove("ticket").remove("pairSecret").apply()
    }

    fun ticket(ctx: Context): String? = prefs(ctx).getString("ticket", null)
    fun setTicket(ctx: Context, ticket: String) = prefs(ctx).edit().putString("ticket", ticket).apply()

    /** Start the tunnel automatically after reboot (if it was running before). */
    fun autostart(ctx: Context): Boolean = prefs(ctx).getBoolean("autostart", true)
    fun setAutostart(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("autostart", on).apply()

    /**
     * After a session ends: false = turn USB debugging off (default, safest);
     * true = keep the daemon so Connect works on cellular; pause manually for banking.
     */
    // On by default: it costs nothing (adbd idle on USB, the helper idle on
    // loopback) and it's what makes Mirror work from cellular. The reason to
    // turn it off is a banking app that objects to USB debugging; Pause covers
    // that case too.
    fun keepReady(ctx: Context): Boolean = prefs(ctx).getBoolean("keepReady", true)

    /** When this was last changed, so the two devices can tell whose copy is newer. */
    fun keepReadyAt(ctx: Context): Long = prefs(ctx).getLong("keepReadyAt", 0)

    fun setKeepReady(ctx: Context, on: Boolean, at: Long = System.currentTimeMillis()) =
        prefs(ctx).edit().putBoolean("keepReady", on).putLong("keepReadyAt", at).apply()

    /** Android refused to let the app change debugging settings (see [DebugSwitch]). */
    fun debugRefused(ctx: Context): Boolean = prefs(ctx).getBoolean("debugRefused", false)
    fun setDebugRefused(ctx: Context, on: Boolean) {
        if (debugRefused(ctx) != on) prefs(ctx).edit().putBoolean("debugRefused", on).apply()
    }

    /** The helper couldn't start because of that: wireless debugging has to be switched on by hand. */
    fun needsWirelessDebugging(ctx: Context): Boolean = prefs(ctx).getBoolean("needsWirelessDebugging", false)
    fun setNeedsWirelessDebugging(ctx: Context, on: Boolean) {
        if (needsWirelessDebugging(ctx) != on) prefs(ctx).edit().putBoolean("needsWirelessDebugging", on).apply()
    }

    /** "Pause for banking": USB debugging stays off until this time (epoch ms). */
    fun pausedUntil(ctx: Context): Long = prefs(ctx).getLong("pausedUntil", 0)
    fun setPausedUntil(ctx: Context, t: Long) = prefs(ctx).edit().putLong("pausedUntil", t).apply()

    /**
     * Whether the internet tunnel should run. Off means Bluetooth only: the Mac
     * can't connect from afar, but notifications and clipboard still work nearby
     * and the phone stops paying for relay keepalives.
     */
    // Off by default: Nearby costs nothing, and the Mac switches the tunnel on
    // over Bluetooth for a session and off again afterwards. "Anywhere" is for
    // when you'll be out of Bluetooth range and want to mirror anyway.
    fun tunnelEnabled(ctx: Context): Boolean = prefs(ctx).getBoolean("tunnelEnabled", false)
    fun setTunnelEnabled(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("tunnelEnabled", on).apply()

    /** Whether the user last left the tunnel on. */
    fun wantRunning(ctx: Context): Boolean = prefs(ctx).getBoolean("wantRunning", false)
    fun setWantRunning(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("wantRunning", on).apply()

    /** Post the status notification on a minimum-importance channel: no icon in the status bar. */
    fun quietStatus(ctx: Context): Boolean = prefs(ctx).getBoolean("quietStatus", false)
    fun setQuietStatus(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("quietStatus", on).apply()

    /** The first-run screens are over: finished, skipped, or from before they existed. */
    fun onboarded(ctx: Context): Boolean {
        val p = prefs(ctx)
        if (!p.contains("onboarded") && setupDone(ctx)) p.edit().putBoolean("onboarded", true).apply()
        return p.getBoolean("onboarded", false)
    }
    fun setOnboarded(ctx: Context) = prefs(ctx).edit().putBoolean("onboarded", true).apply()

    /**
     * This permission's settings screen was opened from Bridge. Some phones
     * never report some permissions as granted, so after that Bridge says
     * "Opened" instead of asking for ever.
     */
    fun accessOpened(ctx: Context, id: String): Boolean = prefs(ctx).getBoolean("opened.$id", false)
    fun setAccessOpened(ctx: Context, id: String) = prefs(ctx).edit().putBoolean("opened.$id", true).apply()

    /** This install was counted (see [Report]). */
    fun installCounted(ctx: Context) = prefs(ctx).getBoolean("installCounted", false)
    fun setInstallCounted(ctx: Context) = prefs(ctx).edit().putBoolean("installCounted", true).apply()

    /** Whether the user has ever gone through setup (a ticket exists and a computer granted the permission). */
    fun setupDone(ctx: Context): Boolean = ticket(ctx) != null && AdbToggle.isGranted(ctx)

    // MARK: notification filters

    /** Drop notifications Android itself showed silently (no sound, no peek). */
    /**
     * "Share codes with computers": sign-in codes from texts and email get a
     * Copy button on the computers (including ones Android hides from
     * notification listeners), and computers may ask for Authenticator's
     * codes. Off by default; turning it on asks first (BridgeScreen).
     */
    fun shareCodes(ctx: Context): Boolean = prefs(ctx).getBoolean("shareCodes", false)
    fun setShareCodes(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("shareCodes", on).apply()

    /**
     * "Open apps while locked": computers may open an app in its own window
     * without this phone being unlocked first. Off by default (see [LockGate]).
     */
    fun appsWhileLocked(ctx: Context): Boolean = canOpenWhileLocked && prefs(ctx).getBoolean("appsWhileLocked", false)
    /** Before Android 13 every screen locks with the phone, an app's own too. */
    val canOpenWhileLocked = android.os.Build.VERSION.SDK_INT >= 33
    fun setAppsWhileLocked(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("appsWhileLocked", on).apply()

    /**
     * Until when the main screen obeys START, NEARBY and AUTHORIZE: set by
     * TicketProvider's "arm" call, which only the shell (a computer's Set Up
     * Over USB) can make. The activity is exported, so without this any app
     * could switch Bridge on or have it sign a challenge with its ADB key.
     */
    fun shellArmedUntil(ctx: Context): Long = prefs(ctx).getLong("shellArmedUntil", 0)
    fun setShellArmedUntil(ctx: Context, t: Long) = prefs(ctx).edit().putLong("shellArmedUntil", t).commit()

    fun skipSilent(ctx: Context): Boolean = prefs(ctx).getBoolean("skipSilent", true)
    fun setSkipSilent(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("skipSilent", on).apply()

    /** Drop notifications from apps whose Mac twin is open (it shows its own). */
    fun skipOpenOnMac(ctx: Context): Boolean = prefs(ctx).getBoolean("skipOpenOnMac", true)
    fun setSkipOpenOnMac(ctx: Context, on: Boolean) = prefs(ctx).edit().putBoolean("skipOpenOnMac", on).apply()

    /** Per-app switch; apps are on until switched off. */
    fun appMirrored(ctx: Context, pkg: String): Boolean = pkg !in mutedApps(ctx)
    fun setAppMirrored(ctx: Context, pkg: String, on: Boolean) {
        val set = mutedApps(ctx).toMutableSet()
        if (on) set.remove(pkg) else set.add(pkg)
        prefs(ctx).edit().putStringSet("mutedApps", set).apply()
    }
    private fun mutedApps(ctx: Context): Set<String> = prefs(ctx).getStringSet("mutedApps", emptySet()) ?: emptySet()

    /**
     * Apps that have posted a notification since Bridge got access, so the
     * screen can offer a switch for each. Stored as "package\tlabel".
     */
    fun seenApps(ctx: Context): Map<String, String> =
        (prefs(ctx).getStringSet("seenApps", emptySet()) ?: emptySet())
            .mapNotNull { it.split('\t', limit = 2).takeIf { p -> p.size == 2 }?.let { p -> p[0] to p[1] } }
            .toMap()
    /** A computer that has linked: its own name, "mac"/"windows"/"linux", and when it was last seen. */
    data class Computer(val name: String, val platform: String, val lastSeen: Long)

    fun computers(ctx: Context): List<Computer> =
        (prefs(ctx).getStringSet("computers", emptySet()) ?: emptySet())
            .mapNotNull { e -> e.split('\t').takeIf { it.size == 3 }?.let { Computer(it[0], it[1], it[2].toLongOrNull() ?: 0) } }
            .sortedByDescending { it.lastSeen }

    /** Keyed by name: a renamed computer shows up once under its new name. */
    fun rememberComputer(ctx: Context, name: String, platform: String) {
        val clean = name.replace('\t', ' ').trim().take(60).ifEmpty { return }
        val others = computers(ctx).filter { it.name != clean }.take(9)
        val set = (others.map { "${it.name}\t${it.platform}\t${it.lastSeen}" } +
            "$clean\t$platform\t${System.currentTimeMillis()}").toSet()
        prefs(ctx).edit().putStringSet("computers", set).apply()
    }

    fun rememberApp(ctx: Context, pkg: String, label: String) {
        val set = (prefs(ctx).getStringSet("seenApps", emptySet()) ?: emptySet()).toMutableSet()
        if (set.add("$pkg\t$label")) prefs(ctx).edit().putStringSet("seenApps", set).apply()
    }
}
