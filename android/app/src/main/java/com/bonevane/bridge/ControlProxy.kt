package com.bonevane.bridge

import android.content.Context
import android.provider.Settings
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket

/**
 * What dumbpipe forwards incoming tunnel streams to. Each stream is either:
 *
 *  - a session stream for the daemon ("VIDEO …" / "CTRL …", see Daemon.kt), or
 *  - a control line from the Mac: "START" brings the daemon up (turning USB
 *    debugging on); "STOP" ends a session (USB debugging off unless "keep ready"
 *    or on cellular); "LOCKDOWN" forces it off; "PAUSE <min>" / "RESUME";
 *    "MODE keep|lock" sets the keep-ready choice; "STATUS".
 *
 * Careful: streams are matched on their first four bytes, so no control command
 * may begin with VIDE, AUDI, CTRL, CLIP, INST, PUSH, LIST, PULL, FIND, APPS, IMGS, IMGR,
 * SEND, RECV, TREE, THUM, SHAR or NOTI.
 *    Replies are one line: "OK …" or "ERR …".
 *
 * One ticket and one port carry everything, so the Mac's Connect button can
 * enable everything remotely and Disconnect can put the phone back into the
 * "no USB debugging" state that banking apps insist on.
 */
class ControlProxy(private val ctx: Context) {
    companion object {
        const val PORT = 5580
    }

    private var server: ServerSocket? = null

    /** Whether Bridge itself holds the port the tunnel delivers to. */
    val isListening: Boolean get() = server?.let { it.isBound && !it.isClosed } == true

    fun start() {
        if (isListening) return
        // reuseAddress: Bridge restarting quickly mustn't find its own old
        // socket still being let go of and give up on the port.
        val s = ServerSocket().apply {
            reuseAddress = true
            bind(java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), PORT), 8)
        }
        server = s
        Thread({
            while (!s.isClosed) {
                val client = runCatching { s.accept() }.getOrNull() ?: break
                // A computer may hang up in the middle of anything. That ends
                // its stream, never the app.
                Thread({
                    runCatching { handle(client) }.onFailure { TunnelState.log("A computer's connection ended: ${it.message}") }
                    runCatching { client.close() }
                }, "proxy-conn").start()
            }
        }, "proxy-accept").start()
    }

    fun stop() { runCatching { server?.close() }; server = null }

    private fun handle(client: Socket) {
        client.use {
            val input = it.getInputStream()
            // Every stream opens with "AUTH <secret>\n". Without it, whoever
            // reached this port (any app on the phone, any process on the Mac
            // that found dumbpipe's local port) is a stranger and gets nothing.
            val auth = readLine(input, 200)?.takeIf { it.startsWith("AUTH ") }?.substring(5)
            if (!Pairing.matches(ctx, auth)) {
                runCatching { it.getOutputStream().write("ERR unauthorized\n".toByteArray()) }
                // Silent when nothing was said: that's only a computer checking its tunnel is up.
                if (auth != null) TunnelState.log("Refused a stream: wrong or missing pairing secret")
                return
            }
            TunnelState.macSeen()
            val head = ByteArray(4)
            var n = 0
            while (n < 4) {
                val r = input.read(head, n, 4 - n)
                if (r < 0) return
                n += r
            }
            when (String(head)) {
                "VIDE", "AUDI", "CTRL", "CLIP", "INST", "PUSH", "LIST", "PULL", "FIND",
                "SEND", "RECV", "TREE", "THUM", "IMGR" -> pipeToDaemon(it, head)   // daemon streams
                "NOTI" -> notifications(it)
                "SHAR" -> {      // files shared to Bridge from other apps
                    input.read() // the space after "SHAR"
                    if (TunnelState.openStreams.incrementAndGet() == 1) TunnelService.current?.holdWifiAwake(true)
                    try { SharedFiles.serve(ctx, it) } finally {
                        if (TunnelState.openStreams.decrementAndGet() == 0) TunnelService.current?.holdWifiAwake(false)
                        TunnelState.macSeen()
                    }
                }
                "APPS" -> { input.read(); AppList.serve(ctx, it) }
                "IMGS" -> { input.read(); ClipImage.serve(ctx, it) }
                else -> control(it, head)
            }
        }
    }

    /** Session streams go to the shell-uid daemon, which relays scrcpy-server's sockets. */
    private fun pipeToDaemon(client: Socket, head: ByteArray) {
        // A session's worth of traffic is starting: keep the radio responsive
        // while it lasts, and let it idle again afterwards.
        if (TunnelState.openStreams.incrementAndGet() == 1) {
            TunnelService.current?.holdWifiAwake(true)
        }
        // The video stream is what "mirroring" means on the phone's screen.
        val video = String(head) == "VIDE"
        var start = head
        var app: String? = null
        if (video) {
            val line = readLine(client.getInputStream(), 4096) ?: ""
            val words = line.split(' ')
            // Which app a screen of its own is for (for us and the helper, not scrcpy).
            app = words.firstOrNull { it.startsWith("bridge_app=") }?.substringAfter('=')
            val refusal = when {
                // The hidden screen of an app is only for whoever names the app.
                words.any { it.startsWith("display_id=") } -> "ERR not allowed"
                words.none { it.startsWith("new_display") } -> { app = null; null }
                app.isNullOrEmpty() -> "ERR no app named"
                !LockGate.mayOpen(ctx, app) -> "ERR phone locked"
                else -> null
            }
            if (refusal != null) {
                runCatching { client.getOutputStream().write("$refusal\n".toByteArray()) }
                if (TunnelState.openStreams.decrementAndGet() == 0) TunnelService.current?.holdWifiAwake(false)
                return
            }
            // Before Android 14 an app's screen can't be kept awake while the phone's own is off, so it
            // may stay black; the computer says so (see the helper's "dark").
            val dark = app != null && android.os.Build.VERSION.SDK_INT < 34 &&
                ctx.getSystemService(android.hardware.display.DisplayManager::class.java)
                    .getDisplay(android.view.Display.DEFAULT_DISPLAY)?.state != android.view.Display.STATE_ON
            start = head + (line + (if (dark) " bridge_dark=1" else "") + "\n").toByteArray()
        }
        app?.let(LockGate::opened)
        if (video && TunnelState.videoStreams.incrementAndGet() == 1) TunnelState.notifyListeners()
        try { pipeToDaemonInner(client, start) } finally {
            app?.let(LockGate::closed)
            if (TunnelState.openStreams.decrementAndGet() == 0) {
                TunnelService.current?.holdWifiAwake(false)
            }
            if (video && TunnelState.videoStreams.decrementAndGet() == 0) TunnelState.notifyListeners()
            TunnelState.macSeen()
        }
    }

    private fun pipeToDaemonInner(client: Socket, head: ByteArray) {
        val (daemon, _) = DaemonManager.open(timeoutMs = 0)
            ?: run { TunnelState.log("session stream refused: no genuine helper running"); return }
        daemon.use {
            it.getOutputStream().write(head)
            val t = Thread { pump(it.getInputStream(), client.getOutputStream()); runCatching { client.shutdownOutput() } }
            t.start()
            pump(client.getInputStream(), it.getOutputStream())
            runCatching { it.shutdownOutput() }
            t.join()
        }
    }

    /** One line, without pulling a byte past the newline (the rest is binary). */
    private fun readLine(input: InputStream, max: Int): String? {
        val sb = StringBuilder()
        while (sb.length < max) {
            val c = input.read()
            if (c < 0) return null
            if (c == '\n'.code) return sb.toString()
            sb.append(c.toChar())
        }
        return null
    }

    private fun pump(from: InputStream, to: OutputStream) {
        val buf = ByteArray(64 * 1024)
        runCatching {
            while (true) {
                val r = from.read(buf)
                if (r < 0) break
                to.write(buf, 0, r); to.flush()
            }
        }
    }

    /**
     * Streams notifications to the Mac, one per line, until it disconnects.
     * Needs no daemon: [NotificationRelay] is plain app code, so this works even
     * with USB debugging off.
     */
    private fun notifications(client: Socket) {
        val out = client.getOutputStream()
        if (!NotificationRelay.hasAccess(ctx)) {
            out.write("ERR notification access not granted on the phone\n".toByteArray()); out.flush(); return
        }
        out.write("OK\n".toByteArray()); out.flush()

        // onNotificationPosted runs on the main thread, where Android forbids
        // socket writes, so the callback only queues and this thread does the
        // writing. The blank line every 30 s is a keepalive: writing is also how
        // we notice the Mac has gone.
        val queue = java.util.concurrent.LinkedBlockingQueue<String>(200)
        val listener: (String) -> Unit = { queue.offer(it) }
        NotificationRelay.subscribe(listener)
        try {
            while (true) {
                val line = queue.poll(30, java.util.concurrent.TimeUnit.SECONDS)
                out.write(((line ?: "") + "\n").toByteArray())
                out.flush()
            }
        } catch (e: Exception) {
            TunnelState.log("Notification stream ended: ${e.message}")
        } finally {
            NotificationRelay.unsubscribe(listener)
        }
    }

    private fun control(client: Socket, head: ByteArray) {
        val rest = client.getInputStream().bufferedReader().readLine() ?: ""
        val line = (String(head) + rest).trim()
        val out = client.getOutputStream()
        fun reply(s: String) { out.write("$s\n".toByteArray()); out.flush() }
        TunnelState.log("Mac: $line")
        when (line.substringBefore(' ')) {
            // "START by=<computer name>": the name is for "Mirroring to …".
            "START" -> runCatching {
                line.substringAfter("by=", "").trim().takeIf { it.isNotEmpty() }?.let { TunnelState.sessionBy = it.take(60) }
                TunnelState.userStoppedAt = 0
                DaemonManager.start(ctx)
            }
                .onSuccess { reply("OK daemon running") }
                .onFailure { reply("ERR ${it.message}") }
            "STOP" -> {
                // Reply first: the reply goes over the tunnel, which may be
                // about to be switched off. endSession waits for the streams.
                reply("OK session over")
                TunnelService.endSession(ctx, "A computer (over the tunnel)")
            }
            "LOCKDOWN" -> reply(outcome(DaemonManager.stop(ctx, force = true)))
            "PAUSE" -> {
                val minutes = line.substringAfter(' ', "15").trim().toIntOrNull() ?: 15
                val policy = TunnelService.current?.policy
                reply(outcome(policy?.pause(minutes) ?: DaemonManager.stop(ctx, force = true)))
            }
            "RESUME" -> { TunnelService.current?.policy?.resume(); reply("OK resuming") }
            "MODE" -> {   // MODE keep | MODE lock: the Mac mirrors the user's setting
                val keep = line.substringAfter(' ', "").trim() == "keep"
                Prefs.setKeepReady(ctx, keep)
                reply("OK mode=${if (keep) "keep" else "lock"}")
            }
            // Authenticator's codes, as over Bluetooth, on one line: the
            // answer's lines are joined with the record separator (U+001E).
            "CODES" -> reply("OK " + Codes.authenticator(ctx, "a computer over the tunnel").replace('\n', '\u001e'))
            // An app's own window was closed: close its screen (and the app) now,
            // instead of waiting for a computer that isn't coming back.
            "CLOSEAPP" -> {
                val app = line.substringAfter(' ', "").trim()
                if (!app.matches(Regex("[A-Za-z0-9_.]+"))) reply("ERR no app named")
                else {
                    reply(DaemonManager.call("CLOSEAPP $app", timeoutMs = 8_000)?.firstOrNull() ?: "ERR helper not running")
                    LockGate.forget(app)
                }
            }
            // A video of an app's own window ended: was that a dropped connection,
            // or did the app close itself or move to the phone's own screen?
            "APPLEFT" -> {
                val app = line.substringAfter(' ', "").trim()
                if (!app.matches(Regex("[A-Za-z0-9_.]+"))) reply("ERR no app named")
                else reply(DaemonManager.call("APPLEFT $app")?.firstOrNull() ?: "ERR helper not running")
            }
            // Open what a notification points to, while mirroring.
            "OPEN" -> {
                val id = line.substringAfter(' ', "").trim().toIntOrNull()
                val answer = if (id == null) null else DaemonManager.call("OPENNOTIF $id")?.firstOrNull()
                reply(answer ?: "ERR helper not running")
            }
            "STATUS" -> {
                val adb = AdbToggle.isEnabled(ctx)
                val paused = TunnelService.current?.policy?.isPaused ?: false
                reply("OK adb=$adb daemon=${DaemonManager.isDaemonAlive()} keep=${Prefs.keepReady(ctx)}" +
                    " keepAt=${Prefs.keepReadyAt(ctx)}" +
                    " paused=$paused notif=${NotificationRelay.hasAccess(ctx)}" +
                    // "Stop mirroring" pressed on the phone just now: the
                    // computer must not take the end of the video for a
                    // dropped connection and start mirroring again.
                    " stopped=${TunnelState.stoppedByUser} shared=${SharedFiles.countFor(TunnelState.sessionBy)}")
            }
            else -> reply("ERR unknown command")
        }
    }

    /** What [DaemonManager.stop] says, as a reply. */
    private fun outcome(said: String) = (if (said.startsWith("couldn't")) "ERR " else "OK ") + said
}
