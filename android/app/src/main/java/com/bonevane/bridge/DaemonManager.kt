package com.bonevane.bridge

import android.content.Context
import android.provider.Settings
import java.net.InetSocketAddress
import java.net.Socket

/**
 * Starts and stops the shell-uid [Daemon] from inside the app, no computer needed.
 *
 * Precondition: this app holds WRITE_SECURE_SETTINGS (granted once over USB by
 * the Mac, or by an earlier daemon), so it can switch USB debugging on for the
 * session and off again afterwards.
 *
 * Steps: enable USB debugging (adbd must stay alive: ADB-spawned processes die
 * with it) → open the wireless-debugging door for a second → `app_process` the
 * daemon → wait for it on 5577. adbd never listens on TCP.
 */
object DaemonManager {
    const val DAEMON_PORT = 5577

    /**
     * A genuine helper answers (it proves the secret, see [open]). A port
     * that's merely open isn't enough: after an update the old helper, which
     * can't do the handshake, still holds it, and so could another app.
     *
     * Asks again, with more patience, before calling it gone: on a busy phone one
     * slow answer would tell every computer the clipboard only goes one way.
     */
    fun isDaemonAlive(): Boolean =
        probe(timeoutMs = 800) != null || (portOpen(DAEMON_PORT) && probe(timeoutMs = 2500) != null)

    /** The helper that answers was started from an older install of the app. */
    fun isStale(ctx: Context): Boolean {
        // Something holds the port but can't prove the secret: a helper from
        // before the handshake existed (replace it), or a squatter.
        val hello = probe() ?: return portOpen(DAEMON_PORT)
        val apk = hello.substringAfter("apk=", "")
        return apk.isNotEmpty() && apk != ctx.applicationInfo.sourceDir
    }

    private fun portOpen(port: Int): Boolean = runCatching {
        Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 300) }; true
    }.getOrDefault(false)

    /**
     * A connection to the helper that has proved, both ways, that each side
     * knows the pairing secret, without either side ever sending it:
     *
     *   helper → "bridge-challenge <nonce>"
     *   app    → "PROVE <hmac(secret, "app:"+nonce)> <our nonce>"
     *   helper → "bridge-daemon uid=… apk=… proof=<hmac(secret, "helper:"+our nonce)>"
     *
     * Anything else on the port (another app squatting it while the helper is
     * down, a helper from an older version) gets nothing it can use, and is
     * treated as no helper at all. Returns the socket, past the hello, and the
     * hello itself; the caller closes the socket. Null if there's no genuine helper.
     */
    fun open(timeoutMs: Int = 3000, connectMs: Int = 1000): Pair<Socket, String>? {
        val s = Socket()
        return runCatching {
            s.connect(InetSocketAddress("127.0.0.1", DAEMON_PORT), connectMs)
            s.soTimeout = minOf(timeoutMs, 3000).coerceAtLeast(300)
            val input = s.getInputStream()
            val challenge = readLine(input)?.takeIf { it.startsWith("bridge-challenge ") }
                ?.removePrefix("bridge-challenge ")?.trim() ?: error("no challenge")
            val secret = Prefs.pairSecret(AppContext.value)
            val ours = Pairing.nonce()
            s.getOutputStream().write("PROVE ${Pairing.hmac(secret, "app:$challenge")} $ours\n".toByteArray())
            s.getOutputStream().flush()
            val hello = readLine(input)?.takeIf { it.startsWith("bridge-daemon") } ?: error("refused")
            val proof = hello.substringAfter(" proof=", "").substringBefore(' ')
            if (!Pairing.hmacMatches(secret, "helper:$ours", proof)) error("the helper couldn't prove the secret")
            s.soTimeout = timeoutMs
            s to hello
        }.getOrElse { runCatching { s.close() }; null }
    }

    /** One line, byte by byte (nothing read past it), at most 4 KB. */
    fun readLine(input: java.io.InputStream): String? {
        val sb = StringBuilder()
        while (sb.length < 4096) {
            val c = input.read()
            if (c < 0) return if (sb.isEmpty()) null else sb.toString()
            if (c == '\n'.code) return sb.toString()
            sb.append(c.toChar())
        }
        return null
    }

    /**
     * Returns the daemon's hello line ("bridge-daemon uid=2000 pid=… up=…s") or
     * null if no genuine helper answers (see [open]).
     */
    fun probe(timeoutMs: Int = 500): String? =
        open(timeoutMs = timeoutMs, connectMs = timeoutMs)?.let { (s, hello) -> runCatching { s.close() }; hello }

    /** The phone's "Stop mirroring": asks the helper to end every screen session. Blocking. */
    fun endSessions(): String =
        call("ENDSESSIONS")?.firstOrNull() ?: "couldn't reach the helper"

    /**
     * One command to the helper; its reply lines up to the first empty one (or
     * the end). Null if the helper isn't there. Blocking.
     */
    fun call(command: String, timeoutMs: Int = 3000): List<String>? {
        val (s, _) = open(timeoutMs) ?: return null
        return runCatching {
            s.use {
                it.getOutputStream().write("$command\n".toByteArray())
                it.getOutputStream().flush()
                val input = it.getInputStream().bufferedReader()
                generateSequence { input.readLine() }.takeWhile { line -> line.isNotEmpty() }.toList()
            }
        }.getOrNull()
    }

    /** A notification's real title and text, read by the helper past Android's redaction. */
    fun notificationText(key: String): Pair<String, String>? {
        val reply = call("NOTIFTEXT $key")?.firstOrNull() ?: return null
        if (!reply.startsWith("OK ")) return null
        val rest = reply.removePrefix("OK ")
        return rest.substringBefore('\t') to rest.substringAfter('\t', "")
    }

    private fun started(ctx: Context) {
        Prefs.setNeedsWirelessDebugging(ctx, false)
        TunnelState.macSeen()        // the 10 quiet minutes before a lock-down start here
        Health.changed(ctx)
    }

    /** Blocking; call from a background thread. Throws with a readable message on failure. */
    fun start(ctx: Context) {
        try {
            startHelper(ctx)
        } catch (e: DebugSwitch.Refused) {
            Prefs.setNeedsWirelessDebugging(ctx, true)
            Health.changed(ctx)
            throw e
        }
    }

    private fun startHelper(ctx: Context) {
        val hello = probe()
        // Something holds the port but can't prove the secret: a helper from
        // before this handshake existed, one left over from a reinstall, or
        // another app squatting the port. It never gets the secret either way.
        val squatter = hello == null && portOpen(DAEMON_PORT)
        hello?.let {
            // A daemon from before an app update still runs the old code from a
            // directory that no longer exists; replace it.
            val apk = it.substringAfter("apk=", "").substringBefore(' ')
            if (apk == ctx.applicationInfo.sourceDir) { TunnelState.log("Daemon already running"); started(ctx); return }
            TunnelState.log("Daemon is from an older install; restarting it")
            // Where only the helper may switch wireless debugging on, the old
            // one has to do that for the new one before it goes.
            if (DebugSwitch.refuses(ctx)) runCatching { DebugSwitch.put(ctx, DebugSwitch.WIFI, 1) }
            call("QUIT", timeoutMs = 2000)
            Thread.sleep(500)
        }

        if (!AdbToggle.isGranted(ctx)) {
            error("WRITE_SECURE_SETTINGS not granted yet; run \"Set up over USB\" once")
        }
        // A shell-uid squatter can't be told to quit, and a new helper can't
        // bind while it's there, so every start would fail forever. Restarting
        // USB debugging kills adbd's whole process group, which clears an old
        // helper. (An ordinary app squatting the port survives that; then the
        // new helper can't start, and Bridge says so rather than talking to it.)
        if (squatter && AdbToggle.isEnabled(ctx)) {
            TunnelState.log("A helper that doesn't know the pairing secret holds port $DAEMON_PORT; clearing it")
            AdbToggle.set(ctx, false)
            for (i in 1..20) { if (!portOpen(DAEMON_PORT)) break; Thread.sleep(250) }
            Thread.sleep(500)
        }
        if (!AdbToggle.isEnabled(ctx)) {
            AdbToggle.set(ctx, true)
        }

        // Safety net: if adbd is in TCP mode (a leftover `adb tcpip` from before a
        // reboot clears it), switch it back to USB-only first. This restarts adbd,
        // so it has to happen before we spawn anything.
        if (portOpen(5555)) {
            TunnelState.log("adbd is listening on TCP 5555; switching it back to USB mode")
            WifiBootstrap.withAdb(ctx) { it.service("usb:") }
            Thread.sleep(2000)
        }

        WifiBootstrap.withAdb(ctx) {
            TunnelState.log("Connected to adbd")
            // Keep the permission fresh (idempotent), then spawn the daemon detached.
            it.shell("pm grant ${ctx.packageName} android.permission.WRITE_SECURE_SETTINGS")
            val apk = ctx.applicationInfo.sourceDir
            // The legacy `shell:` service gives us a PTY that adbd hangs up when the
            // shell exits, so the daemon must be in its own session (setsid), not
            // attached to the PTY (</dev/null), and the shell waits 1 s for that.
            // No secret here: if this "adbd" were an impostor (any app can
            // advertise a wireless-debugging port on this phone), it would get
            // it. The helper fetches it itself from TicketProvider, which only
            // answers the shell user.
            val cmd = "(CLASSPATH=$apk exec setsid app_process / com.bonevane.bridge.Daemon " +
                "</dev/null >/data/local/tmp/bridge-daemon.out 2>&1) & sleep 1"
            it.shell(cmd)
        }

        for (attempt in 1..20) {
            probe()?.let {
                TunnelState.log("Daemon up: $it")
                started(ctx)
                TunnelService.current?.ble?.sendStatus()
                return
            }
            Thread.sleep(250)
        }
        if (portOpen(DAEMON_PORT)) error("another app is holding the helper's port ($DAEMON_PORT); restart the phone to clear it")
        error("daemon did not answer on $DAEMON_PORT")
    }

    /**
     * Turns USB debugging off, which takes the daemon down with it (init kills
     * adbd's whole cgroup). This is the "lock down" state banking apps want.
     *
     * Exception, agreed with Bone: on cellular (no Wi-Fi) the daemon stays up,
     * because starting it again needs wireless debugging, which needs Wi-Fi;
     * locking down there would mean no way back in until the next Wi-Fi.
     * Returns a one-line description of what happened.
     */
    fun stop(ctx: Context, force: Boolean = false): String {
        if (!force && Prefs.keepReady(ctx)) {
            TunnelState.log("Disconnect: keeping the daemon (\"keep ready\" is on)")
            return "kept ready (setting)"
        }
        if (!force && !onWifi(ctx)) {
            TunnelState.log("Disconnect on cellular: keeping the daemon (no Wi-Fi to restart it)")
            return "kept ready: phone is on cellular"
        }
        if (!AdbToggle.set(ctx, false)) return "couldn't turn USB debugging off; turn it off in Developer options"
        TunnelState.log("Daemon stopped")
        TunnelService.current?.ble?.sendStatus()
        return "stopped, USB debugging off"
    }

    fun onWifi(ctx: Context): Boolean {
        val cm = ctx.getSystemService(android.net.ConnectivityManager::class.java)
        val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return false
        return caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI)
    }
}
