package com.bonevane.bridge

import android.net.LocalSocket
import android.net.LocalSocketAddress
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap

/**
 * The privileged half of Bridge: a process running as the *shell* user (uid
 * 2000), outside the app sandbox, started the way scrcpy and Shizuku start
 * theirs (see DaemonManager):
 *
 *   CLASSPATH=<our apk> app_process / com.bonevane.bridge.Daemon
 *
 * It listens on 127.0.0.1:5577. Every connection first gets a hello line, then
 * may send one command line:
 *
 *   VIDEO <scrcpy options…>   spawn scrcpy's server for this session; this
 *                             connection then carries its raw video stream
 *   AUDIO <scid>              attach to that session's audio stream (AAC)
 *   CTRL <scid>               attach to that session's control stream
 *   LIST <dir>                a folder in shared storage, one entry per line
 *   PULL <file>               a file from shared storage: "OK <size>" + bytes
 *   SEND <size>\t<key>\t<dir>\t<name>   like PUSH, but into any folder of shared
 *                             storage (<name> may hold subfolders), and resumable
 *   RECV <offset>\t<size>\t<mtime>\t<file>   like PULL, from <offset> on
 *   TREE <dir>                every file below a folder, as LIST prints them
 *   CLIP                      a standalone clipboard channel: a control-only
 *                             scrcpy-server (no video), relayed both ways, so
 *                             the clipboard syncs without a mirroring window
 *   PUSH <bytes> <name>       then that many bytes: saves the file into
 *                             /sdcard/Download and asks Android to index it
 *   INSTALL <bytes>           then that many bytes of APK: installs it with
 *                             `pm install` (shell may), so updates need no cable
 *   QUIT                      exit (the app does this after it was updated,
 *                             because this process still points at the old APK)
 *
 * scrcpy's server only talks over a Unix "localabstract" socket, which the app
 * (untrusted uid) isn't allowed to reach; a shell process is. So the daemon's
 * job here is to spawn it and relay its two streams to loopback TCP for the app.
 */
object Daemon {
    private const val PORT = 5577
    private const val SCRCPY_VERSION = "5.2"  // must match the bundled jar
    private val LOG = File("/data/local/tmp/bridge-daemon.log")

    private class Session(val scid: String, val process: Process, val audio: LocalSocket?, val control: LocalSocket, val screen: AppScreens.Screen?)
    private val sessions = ConcurrentHashMap<String, Session>()
    /** Handed on to a successor after an update (shell to shell, never through adbd). */
    @Volatile private var pairSecret = ""

    @JvmStatic
    fun main(args: Array<String>) {
        val started = System.currentTimeMillis()
        val uid = android.os.Process.myUid()
        val pid = android.os.Process.myPid()
        // One log for all helpers, for ever: start it over when it gets long.
        runCatching { if (LOG.length() > 1_000_000) LOG.delete() }
        log("started uid=$uid pid=$pid")

        // Any app on the phone can reach this loopback port, so without the
        // pairing secret the shell uid would be a gift to whoever asked first.
        // A computer over USB (real adbd) and a predecessor after an update
        // hand it over in the environment; the app doesn't (its adbd might be
        // an impostor), so then fetch it from TicketProvider, which only
        // answers the shell user, i.e. us.
        val secret = System.getenv("BRIDGE_SECRET")?.takeIf { it.isNotBlank() }
            ?: secretFromApp()
            ?: run { log("refusing to start: no pairing secret"); System.exit(2); return }
        pairSecret = secret

        // reuseAddress: a successor spawned by install() binds this port a
        // second after its predecessor exits, before the kernel has let go.
        val server = ServerSocket().apply {
            reuseAddress = true
            bind(java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), PORT), 4)
        }
        while (true) {
            val s = server.accept()
            Thread {
                runCatching {
                    s.soTimeout = 3000
                    // Both sides prove the secret without sending it (see
                    // DaemonManager.open): the app learns this is the real
                    // helper, and we learn it's the real app.
                    val challenge = nonce()
                    s.getOutputStream().write("bridge-challenge $challenge\n".toByteArray())
                    s.getOutputStream().flush()
                    val words = readLine(s.getInputStream())?.split(' ').orEmpty()
                    if (words.size != 3 || words[0] != "PROVE" ||
                        !java.security.MessageDigest.isEqual(hmac(secret, "app:$challenge").toByteArray(), words[1].toByteArray())) {
                        // A plain connect-and-close is a liveness check; only log real attempts.
                        if (words.isNotEmpty()) {
                            s.getOutputStream().write("ERR unauthorized\n".toByteArray())
                            log("refused a connection: it couldn't prove the pairing secret")
                        }
                        return@runCatching
                    }
                    val up = (System.currentTimeMillis() - started) / 1000
                    val apk = System.getenv("CLASSPATH") ?: "?"
                    val proof = hmac(secret, "helper:${words[2]}")
                    s.getOutputStream().write("bridge-daemon uid=$uid pid=$pid up=${up}s apk=$apk proof=$proof\n".toByteArray())
                    s.getOutputStream().flush()
                    handle(s)
                }.onFailure { log("connection error: $it") }
                runCatching { s.close() }
            }.start()
        }
    }

    private fun handle(s: Socket) {
        s.soTimeout = 3000
        val line = readLine(s.getInputStream()) ?: return  // plain probe: hello only
        s.soTimeout = 0
        val cmd = line.substringBefore(' ')
        val rest = line.substringAfter(' ', "")
        when (cmd) {
            "VIDEO" -> video(s, rest)
            "AUDIO" -> audio(s, rest.trim())
            "CTRL" -> control(s, rest.trim())
            "CLIP" -> clip(s)
            "PUSH" -> push(s, rest)
            "LIST" -> list(s, rest.trim())
            "FIND" -> find(s, rest)
            "SEND" -> receive(s, rest)
            "RECV" -> send(s, rest)
            "TREE" -> tree(s, rest)
            "THUM" -> thumbnails(s)
            "IMGR" -> clipImages(s)
            "OPENNOTIF" -> openNotification(s, rest.trim().toIntOrNull())
            // Only the app asks these (computers can't reach them: ControlProxy
            // relays just the stream commands), and only with "Share codes" on.
            "NOTIFTEXT" -> notifText(s, rest.trim())
            "AUTHCODES" -> authCodes(s)
            "WALLPAPER" -> wallpaper(s, rest)
            "ENDSESSIONS" -> endSessions(s)
            "SETTING" -> changeSetting(s, rest.trim().split(' '))
            "CLOSEAPP" -> reply(s, "OK closed ${screens.close(rest.trim().ifEmpty { null })}")
            "APPLEFT" -> reply(s, if (screens.hasLeft(rest.trim())) "OK yes" else "OK no")
            "PULL" -> pull(s, rest.trim())
            "INSTALL" -> install(s, rest.trim().toLongOrNull() ?: 0)
            // How the last INSTALL went, for the app: it replies before `pm`
            // runs (see install), so this is the only way a failure gets back.
            "LASTINSTALL" -> reply(s, "OK $lastInstall")
            "QUIT" -> { log("quit requested"); reply(s, "OK bye"); System.exit(0) }
            else -> s.getOutputStream().write("ERR unknown command\n".toByteArray())
        }
    }

    /**
     * A debugging setting Android won't let the app change (see [DebugSwitch]).
     * Off means adbd may take us down with it, so the answer goes first then.
     */
    private fun changeSetting(s: Socket, words: List<String>) {
        if (words.size != 2 || !DebugSwitch.isAllowed(words[0], words[1])) { reply(s, "ERR not a setting to change"); return }
        fun put() = ProcessBuilder("settings", "put", "global", words[0], words[1]).redirectErrorStream(true).start().run {
            val said = inputStream.bufferedReader().readText().trim()
            if (waitFor() == 0 && said.isEmpty()) "OK" else "ERR ${said.lineSequence().firstOrNull()}"
        }
        if (words[0] == DebugSwitch.USB && words[1] == "0") {
            reply(s, "OK")
            s.shutdownOutput()
            log("USB debugging off: ${put()}")
        } else reply(s, put())
    }

    /** Spawns scrcpy-server and pipes its video socket to [s]. Blocks for the session. */
    private fun video(s: Socket, options: String) {
        val words = options.split(' ').filter { it.isNotBlank() }
        val app = words.firstOrNull { it.startsWith("bridge_app=") }?.substringAfter('=')
        val spec = words.firstOrNull { it.startsWith("new_display=") }?.substringAfter('=')
        // An app in its own window: film a screen that outlives this stream (see AppScreen).
        val joined = if (app != null && spec != null) {
            // A window that was closed just now may still be winding down.
            val until = System.nanoTime() + 4_000_000_000
            var answer: Pair<AppScreens.Screen, Boolean>? = null
            while (true) {
                try { answer = screens.join(app, spec); break } catch (e: AppScreens.Full) {
                    if (System.nanoTime() > until) { reply(s, "ERR ${e.message}"); return }
                    Thread.sleep(250)
                }
            }
            answer
        } else null
        // A computer that can change the quality of a running video asks whether we can too.
        val live = (if ("bridge_rate=1" in words) " rate" else "") + (if ("bridge_dark=1" in words) " dark" else "")
        if (joined == null) { film(s, words.filterNot { it.startsWith("bridge_") }, live); return }
        val (screen, stillThere) = joined
        try {
            val rest = words.filterNot { it.startsWith("bridge_") || it.startsWith("new_display=") || it.startsWith("vd_") }
            // "kept": the app is still there as you left it, so don't start it again.
            film(s, rest + "display_id=${screen.id}", (if (stillThere) " kept" else "") + live, screen)
        } finally { screens.leave(screen) }
    }

    private val screens = AppScreens(::log)

    /** Runs scrcpy with [wanted] and pipes its video to [s]. [note] goes behind the "OK scid=…". */
    private fun film(s: Socket, wanted: List<String>, note: String, screen: AppScreens.Screen? = null) {
        val jar = findJar() ?: run { reply(s, "ERR scrcpy jar not found"); return }
        val scid = "%08x".format((Math.random() * 0x7fffffff).toInt())
        val args = mutableListOf(
            "app_process", "/", "com.genymobile.scrcpy.Server", SCRCPY_VERSION,
            "scid=$scid", "tunnel_forward=true", "audio_codec=aac",
            "send_dummy_byte=false", "log_level=info"
        )
        args += if (android.os.Build.VERSION.SDK_INT >= 33) wanted else soundBefore13(wanted)
        // An app in its own window comes without sound: the phone's sound is
        // one stream, and the mirroring window may be playing it already.
        val silent = "audio=false" in wanted
        if (!silent) args += "audio=true"
        val process = ProcessBuilder(args).apply {
            environment()["CLASSPATH"] = jar
            redirectErrorStream(true)
            redirectOutput(File("/data/local/tmp/scrcpy-server.log"))
            if (screen != null && screen.share()) environment()["BRIDGE_DIRECT"] = "${screen.id}"
        }.start()
        log("session $scid: started scrcpy-server (${args.drop(4).joinToString(" ")})")

        // The server accepts the sockets in a fixed order: video, audio, control.
        val videoSock = connectLocal("scrcpy_$scid") ?: run {
            process.destroy(); reply(s, "ERR scrcpy-server did not start"); return
        }
        val audioSock = if (silent) null else connectLocal("scrcpy_$scid") ?: run {
            videoSock.end(); process.destroy(); reply(s, "ERR audio socket"); return
        }
        val controlSock = connectLocal("scrcpy_$scid") ?: run {
            videoSock.end(); audioSock?.end(); process.destroy(); reply(s, "ERR control socket"); return
        }
        sessions[scid] = Session(scid, process, audioSock, controlSock, screen)
        reply(s, "OK scid=$scid$note")
        // The video only flows phone → computer, so nothing here would notice
        // the computer hanging up while the screen is still (no frames, no
        // failed write). The session then lingered: scrcpy-server kept
        // capturing in the background, and the open stream made the phone
        // think another computer was still mirroring, so it never went back to
        // Nearby. Watch the computer's side; when it closes, end the session.
        val end = { videoSock.end() }
        hangUpWhenClosed(s) { runCatching { end() } }
        screen?.videos?.add(end)
        try {
            pump(videoSock.inputStream, s.getOutputStream())
        } finally {
            log("session $scid: video ended")
            screen?.videos?.remove(end)
            sessions.remove(scid)
            runCatching { videoSock.end() }
            runCatching { audioSock?.end() }
            runCatching { controlSock.end() }
            process.destroy()
        }
    }

    /**
     * Before Android 13 there's no copying the sound while the phone plays it
     * too, and scrcpy gave none at all when asked to. Its other way takes the
     * sound along: it plays on the computer only.
     */
    private fun soundBefore13(wanted: List<String>) =
        wanted.filterNot { it.startsWith("audio_dup=") }.map { if (it == "audio_source=playback") "audio_source=output" else it }

    /** Pipes a running session's audio stream to [s]. */
    private fun audio(s: Socket, scid: String) {
        val sound = sessions[scid]?.audio ?: run { reply(s, "ERR no such session"); return }
        reply(s, "OK")
        // As for video: a silent phone sends nothing, so notice the hang-up.
        hangUpWhenClosed(s) { runCatching { s.close() } }
        pump(sound.inputStream, s.getOutputStream())
    }

    /**
     * Really ends a scrcpy socket. close() alone doesn't while another thread is
     * waiting to read from it: that read keeps the connection open, so scrcpy
     * never heard, and went on capturing (with an app's own screen left behind
     * on the phone) until the next frame happened to come along.
     */
    private fun LocalSocket.end() {
        runCatching { shutdownInput() }
        runCatching { shutdownOutput() }
        runCatching { close() }
    }

    /**
     * Runs [onClosed] once the computer's side of [s] closes. For streams that
     * only send, the computer never writes after its command line, so a read
     * returning -1 (or failing) means it has gone.
     */
    private fun hangUpWhenClosed(s: Socket, onClosed: () -> Unit) {
        Thread {
            runCatching {
                s.soTimeout = 0
                val input = s.getInputStream()
                while (input.read() >= 0) { /* nothing is expected; ignore */ }
            }
            onClosed()
        }.apply { isDaemon = true }.start()
    }

    /** Attaches [s] to a running session's control stream (both directions). */
    private fun control(s: Socket, scid: String) {
        val session = sessions[scid] ?: run { reply(s, "ERR no such session"); return }
        reply(s, "OK")
        val ctl = session.control
        val t = Thread { pump(ctl.inputStream, s.getOutputStream()) }
        t.start()
        val screen = session.screen?.takeIf { it.takesClicks }
        if (screen == null) pump(s.getInputStream(), ctl.outputStream)
        else {
            runCatching { AppInput.relay(s.getInputStream(), ctl.outputStream, screen::click) }
            screen.click("END")
        }
        runCatching { ctl.end() }
        t.join()
    }

    /**
     * Receives a dropped file and saves it to the phone's Download folder. The
     * shell user is in sdcard_rw, so it may write there; a media-scan broadcast
     * afterwards makes the file show up in Files and the gallery straight away.
     */
    private fun push(s: Socket, args: String) {
        val size = args.substringBefore(' ').trim().toLongOrNull() ?: 0
        val rawName = args.substringAfter(' ', "").trim()
        // Keep the name a plain file name: never let it escape the folder.
        val name = SafeName.of(File(rawName).name).ifEmpty { "bridge-file" }
        if (size <= 0 || size > MAX_PUSH) { reply(s, "ERR size"); return }
        val target = freeName(File("/sdcard/Download"), name)
        runCatching {
            target.outputStream().use { out ->
                val buf = ByteArray(64 * 1024)
                var left = size
                val input = s.getInputStream()
                while (left > 0) {
                    val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (r < 0) error("short upload")
                    out.write(buf, 0, r); left -= r
                }
            }
        }.onFailure { reply(s, "ERR ${it.message}"); target.delete(); return }
        runCatching {
            ProcessBuilder(
                "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                "-d", "file://${target.absolutePath}"
            ).start().waitFor()
        }
        log("pushed ${target.absolutePath} (${target.length()} bytes)")
        reply(s, "OK saved to Download/${target.name}")
    }

    /** "photo.jpg" → "photo (1).jpg" … so a drop never overwrites what's there. */
    private fun freeName(dir: File, name: String): File {
        var f = File(dir, name)
        if (!f.exists()) return f
        val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
        val (stem, ext) = name.substring(0, dot) to name.substring(dot)
        var i = 1
        while (f.exists()) f = File(dir, "$stem (${i++})$ext")
        return f
    }

    /**
     * ENDSESSIONS: the phone's own "Stop mirroring". Every running screen
     * session ends; the computer sees its video stop and closes its window.
     */
    private fun endSessions(s: Socket) {
        val n = sessions.size
        sessions.values.toList().forEach { session ->
            runCatching { session.audio?.end() }
            runCatching { session.control.end() }
            session.process.destroy()
        }
        Thread { Thread.sleep(1_000); screens.close(null) }.start()
        log("ended $n session(s) from the phone")
        reply(s, "OK ended $n")
    }

    /** Shared storage only: what the Files app shows. Never the app-private or system dirs. */
    private const val STORAGE_ROOT = "/storage/emulated/0"

    private fun inStorage(path: String): File? {
        val raw = path.ifEmpty { STORAGE_ROOT }.replaceFirst(Regex("^/sdcard"), STORAGE_ROOT)
        val f = runCatching { File(raw).canonicalFile }.getOrNull() ?: return null
        return f.takeIf { it.path == STORAGE_ROOT || it.path.startsWith("$STORAGE_ROOT/") }
    }

    /**
     * LIST <dir>: "OK", then one line per entry, "d|f <tab> size <tab>
     * modified-ms <tab> name", then an empty line. Names with a tab or
     * newline in them are skipped (they'd break the framing, and are rare).
     */
    private fun list(s: Socket, path: String) {
        val dir = inStorage(path)?.takeIf { it.isDirectory }
            ?: run { reply(s, "ERR not a folder in shared storage"); return }
        val entries = dir.listFiles() ?: run { reply(s, "ERR can't read ${dir.path}"); return }
        val out = StringBuilder("OK ${dir.path}\n")
        entries.sortedWith(compareBy({ !it.isDirectory }, { it.name.lowercase() })).forEach { f ->
            if ('\t' in f.name || '\n' in f.name) return@forEach
            out.append(if (f.isDirectory) 'd' else 'f').append('\t')
                .append(if (f.isDirectory) 0 else f.length()).append('\t')
                .append(f.lastModified()).append('\t').append(f.name).append('\n')
        }
        out.append('\n')
        s.getOutputStream().write(out.toString().toByteArray()); s.getOutputStream().flush()
    }

    /**
     * FIND <dir>\t<words>: files and folders under <dir> (all of shared storage
     * when empty) whose name contains every word, case-insensitively. Same
     * lines as LIST, except the name is the path below <dir>, so the computer
     * can say where each one lives. Hidden folders and Android/ (other apps'
     * data) are skipped, and it stops at 500 matches or 8 seconds.
     */
    private fun find(s: Socket, args: String) {
        val dir = inStorage(args.substringBefore('\t').trim())?.takeIf { it.isDirectory }
            ?: run { reply(s, "ERR not a folder in shared storage"); return }
        val words = args.substringAfter('\t', "").lowercase().split(' ').filter { it.isNotBlank() }
        if (words.isEmpty()) { reply(s, "ERR nothing to search for"); return }
        val out = StringBuilder("OK ${dir.path}\n")
        val deadline = System.currentTimeMillis() + 8_000
        var found = 0
        val queue = ArrayDeque(listOf(dir))
        while (queue.isNotEmpty() && found < 500 && System.currentTimeMillis() < deadline) {
            val d = queue.removeFirst()
            for (f in d.listFiles() ?: continue) {
                if (f.name.startsWith('.') || '\t' in f.name || '\n' in f.name) continue
                if (f.isDirectory && f.path == "$STORAGE_ROOT/Android") continue
                if (f.isDirectory) queue.add(f)
                val name = f.name.lowercase()
                if (words.all { it in name }) {
                    out.append(if (f.isDirectory) 'd' else 'f').append('\t')
                        .append(if (f.isDirectory) 0 else f.length()).append('\t')
                        .append(f.lastModified()).append('\t').append(f.path.removePrefix(dir.path + "/")).append('\n')
                    if (++found >= 500) break
                }
            }
        }
        out.append('\n')
        s.getOutputStream().write(out.toString().toByteArray()); s.getOutputStream().flush()
    }

    /**
     * NOTIFTEXT <key>: "OK <title>\t<text>" of one notification, unredacted.
     * Android 15+ hides code-bearing notifications from ordinary listeners,
     * but `dumpsys notification --noredact` shows the shell user everything.
     */
    private fun notifText(s: Socket, key: String) {
        if (key.isEmpty()) { reply(s, "ERR no key"); return }
        val dump = runCatching {
            ProcessBuilder("dumpsys", "notification", "--noredact").redirectErrorStream(true).start()
                .inputStream.bufferedReader().readText()
        }.getOrElse { reply(s, "ERR dumpsys: ${it.message}"); return }
        val start = dump.indexOf("key=$key:").takeIf { it >= 0 }
            ?: dump.indexOf("key=$key").takeIf { it >= 0 }
            ?: run { reply(s, "ERR not found"); return }
        val end = dump.indexOf("NotificationRecord(", start).let { if (it < 0) dump.length else it }
        val record = dump.substring(start, end)
        fun extra(name: String): String? {
            val at = record.indexOf("android.$name=").takeIf { it >= 0 } ?: return null
            val open = record.indexOf('(', at).takeIf { it >= 0 } ?: return null
            // The value runs to the line that starts the next extra (or closes the bundle).
            val next = Regex("""\n\s+(android\.[\w.]+=|[\w.]+=|\})""").find(record, open)?.range?.first ?: record.length
            return record.substring(open + 1, next).trimEnd().removeSuffix(")")
                .replace('\t', ' ').replace('\n', ' ').trim()
        }
        val title = extra("title").orEmpty()
        val text = listOfNotNull(extra("bigText"), extra("text")).maxByOrNull { it.length }.orEmpty()
        reply(s, "OK $title\t$text")
    }

    /**
     * AUTHCODES: the codes Google Authenticator is showing right now, read even
     * while the phone is locked. "OK <unix ms>" then "<account>\t<code>" lines,
     * then an empty line; or "ERR <why>".
     *
     * How: scrcpy-server makes a private virtual display (the lock screen
     * doesn't cover it) and starts Authenticator there; `uiautomator dump`
     * reads the screen's text (FLAG_SECURE blanks the picture, not the text).
     * Then the display is closed, which closes Authenticator with it. Nothing
     * is shown on the phone's own screen, and the video is thrown away.
     */
    @Synchronized private fun authCodes(s: Socket) {
        val jar = findJar() ?: run { reply(s, "ERR scrcpy jar not found"); return }
        val pm = runCatching {
            ProcessBuilder("pm", "path", AUTHENTICATOR).start().inputStream.bufferedReader().readText()
        }.getOrDefault("")
        if (!pm.contains("package:")) { reply(s, "ERR noapp"); return }

        val scid = "%08x".format((Math.random() * 0x7fffffff).toInt())
        val logFile = File("/data/local/tmp/bridge-codes.log")
        val args = listOf(
            "app_process", "/", "com.genymobile.scrcpy.Server", SCRCPY_VERSION,
            "scid=$scid", "tunnel_forward=true", "audio=false", "control=false",
            "send_device_meta=false", "send_dummy_byte=false", "send_frame_meta=false",
            // Tall and at a low density, so ~40 accounts fit without
            // scrolling (it took the phone's own density otherwise, and only
            // 9 fit); slow and cheap, since nobody watches it.
            "new_display=1080x3600/160", "max_fps=2", "video_bit_rate=500000",
            "power_on=false", "cleanup=false", "log_level=info"
        )
        val process = ProcessBuilder(args).apply {
            environment()["CLASSPATH"] = jar
            redirectErrorStream(true); redirectOutput(logFile)
        }.start()
        val video = connectLocal("scrcpy_$scid")
        // The screen dump holds every code for a moment, so it goes in a
        // folder only the shell user can open, not loose in /data/local/tmp.
        val private = File("/data/local/tmp/bridge-private").apply {
            mkdirs()
            setReadable(false, false); setWritable(false, false); setExecutable(false, false)
            setReadable(true, true); setWritable(true, true); setExecutable(true, true)
        }
        val xml = File(private, "codes.xml")
        try {
            if (video == null) { reply(s, "ERR the hidden screen didn't start"); return }
            Thread { runCatching { val b = ByteArray(64 * 1024); while (video.inputStream.read(b) >= 0) {} } }
                .apply { isDaemon = true }.start()
            val display = (1..50).firstNotNullOfOrNull {
                Regex("""New display: .*\(id=(\d+)\)""").find(runCatching { logFile.readText() }.getOrDefault(""))
                    ?.groupValues?.get(1)?.toIntOrNull() ?: run { Thread.sleep(100); null }
            }
            if (display == null) { reply(s, "ERR the hidden screen didn't start"); return }
            // scrcpy's server has no "start this app" option (its desktop
            // client does that itself), so open Authenticator on the hidden
            // screen the way the shell can: am start --display.
            runCatching {
                ProcessBuilder("am", "start", "--display", "$display", "-W", "-n", "$AUTHENTICATOR/.main.MainActivity")
                    .redirectErrorStream(true).start().waitFor()
            }
            // Wait for Authenticator to draw its list, then read it; scroll for more if it's long.
            val codes = LinkedHashMap<String, String>()
            var lastSize = -1
            var tries = 0
            val giveUpAt = System.currentTimeMillis() + 12_000
            while (tries++ < 12 && System.currentTimeMillis() < giveUpAt) {
                runCatching { ProcessBuilder("uiautomator", "dump", xml.path).redirectErrorStream(true).start().waitFor() }
                val dump = runCatching { xml.readText() }.getOrDefault("")
                xml.delete()
                if (!dump.contains("package=\"$AUTHENTICATOR\"")) { Thread.sleep(300); continue }
                val read = parseAuthenticator(dump)
                if (read.isEmpty()) { Thread.sleep(300); continue }
                read.forEach { (name, code) -> codes.putIfAbsent(name, code) }
                val scrolls = Regex("""otp_recycler_view"[^>]*scrollable="true"""").containsMatchIn(dump)
                if (!scrolls || codes.size == lastSize) break
                lastSize = codes.size
                // A long list: scroll the hidden screen and read again until nothing new shows up.
                runCatching {
                    ProcessBuilder("input", "-d", "$display", "swipe", "540", "3300", "540", "300", "250").start().waitFor()
                }
                Thread.sleep(400)
            }
            if (codes.isEmpty()) {
                reply(s, "ERR nocodes")
                log("authenticator: no codes read (locked by its own screen lock, or no accounts)")
                return
            }
            val out = StringBuilder("OK ${System.currentTimeMillis()}\n")
            codes.forEach { (name, code) -> out.append(name).append('\t').append(code).append('\n') }
            out.append('\n')
            s.getOutputStream().write(out.toString().toByteArray()); s.getOutputStream().flush()
            log("authenticator: read ${codes.size} codes")
        } finally {
            runCatching { video?.close() }
            process.destroy()
            xml.delete()
        }
    }

    private const val AUTHENTICATOR = "com.google.android.apps.authenticator2"

    /** Account names and codes from a uiautomator dump of Authenticator's list. */
    private fun parseAuthenticator(xml: String): List<Pair<String, String>> {
        fun unescape(t: String) = t.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")
            .replace("&quot;", "\"").replace("&apos;", "'").replace("&#10;", " ")
        val nodes = Regex("""<node [^>]*>""").findAll(xml).map { m ->
            val tag = m.value
            val id = Regex("""resource-id="([^"]*)"""").find(tag)?.groupValues?.get(1).orEmpty()
            val text = Regex(""" text="([^"]*)"""").find(tag)?.groupValues?.get(1).orEmpty()
            id to unescape(text)
        }.toList()
        val out = mutableListOf<Pair<String, String>>()
        var name: String? = null
        for ((id, text) in nodes) {
            when {
                id.endsWith("/otp_name") -> name = text.trim()
                id.endsWith("/otp_code") -> {
                    val code = text.filter { it.isDigit() }
                    if (name != null && code.length in 6..10) out += name.replace('\t', ' ') to code
                    name = null
                }
            }
        }
        return out
    }

    /** PULL <file>: "OK <size>", then exactly that many bytes. */
    private fun pull(s: Socket, path: String) {
        val f = inStorage(path)?.takeIf { it.isFile && it.canRead() }
            ?: run { reply(s, "ERR not a readable file in shared storage"); return }
        val size = f.length()
        reply(s, "OK $size")
        runCatching {
            f.inputStream().use { input ->
                val buf = ByteArray(128 * 1024)
                val out = s.getOutputStream()
                var left = size
                while (left > 0) {
                    val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (r < 0) break
                    out.write(buf, 0, r); left -= r
                }
                out.flush()
            }
        }
        log("sent ${f.path} ($size bytes)")
    }

    // MARK: resumable transfers

    /** Half-received files wait here, out of sight, until the computer finishes them. */
    private val PARTIALS = File("$STORAGE_ROOT/.bridge-partial")
    private const val PARTIAL_DAYS = 3L

    /**
     * SEND <size>\t<key>\t<dir>\t<name>. <key> names this exact file (the
     * computer derives it from the path, size and date), so asking again after
     * a dropped connection finds the part that already arrived. We answer
     * "OK <offset>", the computer sends the rest from there, and we answer
     * "OK saved to …" once it's in place. An empty <dir> means Download.
     */
    private fun receive(s: Socket, args: String) {
        val f = args.split('\t', limit = 4)
        val size = f.getOrNull(0)?.trim()?.toLongOrNull() ?: -1
        val key = f.getOrNull(1).orEmpty()
        if (f.size != 4 || size < 0 || size > MAX_PUSH || !key.matches(Regex("[0-9a-f]{16,64}"))) { reply(s, "ERR bad request"); return }
        val dir = inStorage(f[2].ifEmpty { "$STORAGE_ROOT/Download" }) ?: run { reply(s, "ERR not a folder in shared storage"); return }
        // The name may be "Trip/day 1/a.jpg", but must stay below <dir>.
        val wanted = runCatching { File(dir, SafeName.ofPath(f[3])).canonicalFile }.getOrNull()
            ?.takeIf { it.path.startsWith(dir.path + "/") } ?: run { reply(s, "ERR bad name"); return }

        PARTIALS.mkdirs()
        val old = System.currentTimeMillis() - PARTIAL_DAYS * 24 * 3600 * 1000
        PARTIALS.listFiles()?.forEach { if (it.lastModified() < old) it.delete() }
        val part = File(PARTIALS, key)
        // Two connections writing one part would garble it: the newest one wins.
        val mine = Any()
        val previous = receiving.put(key, s to mine)
        previous?.let { (socket, _) -> runCatching { socket.close() }; Thread.sleep(200) }
        try {
            if (part.length() > size) part.delete()
            val have = part.length()
            if (dir.usableSpace < size - have) { reply(s, "ERR the phone is out of space"); return }
            reply(s, "OK $have")
            java.io.FileOutputStream(part, true).use { out ->
                val buf = ByteArray(128 * 1024)
                var left = size - have
                val input = s.getInputStream()
                while (left > 0) {
                    val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (r < 0) { log("transfer of ${wanted.name} stopped with $left bytes to go; keeping the part"); return }
                    out.write(buf, 0, r); left -= r
                }
            }
            wanted.parentFile?.mkdirs()
            val target = freeName(wanted.parentFile ?: dir, wanted.name)
            if (!part.renameTo(target)) { reply(s, "ERR couldn't save into ${wanted.parent}"); return }
            log("received ${target.path} ($size bytes, resumed at $have)")
            reply(s, "OK saved to ${target.path.removePrefix("$STORAGE_ROOT/")}")
            scan(target)
        } catch (e: java.io.IOException) {
            log("transfer of ${wanted.name} stopped: ${e.message}; keeping the part")
            runCatching { reply(s, "ERR ${e.message}") }
        } finally {
            receiving.computeIfPresent(key) { _, v -> if (v.second === mine) null else v }
        }
    }

    private val receiving = ConcurrentHashMap<String, Pair<Socket, Any>>()

    /** Tells Android about a new file, so it shows in Files and the gallery. */
    private fun scan(f: File) {
        runCatching {
            ProcessBuilder("am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                "-d", android.net.Uri.fromFile(f).toString()).redirectErrorStream(true)
                .redirectOutput(File("/dev/null")).start().waitFor()
        }
    }

    /**
     * RECV <offset>\t<size>\t<mtime>\t<file>: the file from <offset> on, if it
     * still has that size and date; from the start if it changed since. The
     * answer says which: "OK <size>\t<mtime>\t<offset>", then the bytes.
     */
    private fun send(s: Socket, args: String) {
        val a = args.split('\t', limit = 4)
        val f = a.getOrNull(3)?.let { inStorage(it) }?.takeIf { it.isFile && it.canRead() }
            ?: run { reply(s, "ERR not a readable file in shared storage"); return }
        val size = f.length()
        val same = a[1].toLongOrNull() == size && a[2].toLongOrNull() == f.lastModified()
        val from = (a[0].toLongOrNull() ?: 0).takeIf { same && it in 0..size } ?: 0
        reply(s, "OK $size\t${f.lastModified()}\t$from")
        runCatching {
            java.io.RandomAccessFile(f, "r").use { input ->
                input.seek(from)
                val buf = ByteArray(128 * 1024)
                val out = s.getOutputStream()
                var left = size - from
                while (left > 0) {
                    val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (r < 0) break
                    out.write(buf, 0, r); left -= r
                }
                out.flush()
            }
        }
        log("sent ${f.path} ($size bytes, from $from)")
    }

    /** WALLPAPER <1 home, 2 lock> <width> <height>: that picture as a base64 JPEG. Only the app asks (see [LockPicture]). */
    private fun wallpaper(s: Socket, rest: String) {
        val (which, w, h) = rest.trim().split(' ').mapNotNull { it.toIntOrNull() }.takeIf { it.size == 3 }
            ?: return reply(s, "ERR which width height")
        if (w !in 1..2000 || h !in 1..4000) return reply(s, "ERR size")
        runCatching { ShellWallpaper.jpeg(which, w, h) }
            .onSuccess { reply(s, "OK " + android.util.Base64.encodeToString(it, android.util.Base64.NO_WRAP)) }
            .onFailure { reply(s, "ERR ${(it as? java.lang.reflect.InvocationTargetException)?.targetException ?: it}".replace('\n', ' ')) }
    }

    /**
     * THUM: then one path per line; each is answered with a 4-byte length and
     * that many bytes of a small JPEG (length 0: no preview). One stream for
     * many pictures, because opening a stream costs several round trips.
     */
    private fun thumbnails(s: Socket) {
        val out = java.io.DataOutputStream(java.io.BufferedOutputStream(s.getOutputStream()))
        reply(s, "OK")
        while (true) {
            val path = readLine(s.getInputStream()) ?: return
            val f = inStorage(path)?.takeIf { it.isFile }
            val jpeg = f?.let {
                runCatching { preview(it) }.onFailure { e -> log("no preview for a .${it.extension}: $e") }.getOrNull()
            } ?: ByteArray(0)
            out.writeInt(jpeg.size); out.write(jpeg); out.flush()
        }
    }

    /**
     * IMGR: pictures copied on the phone, for as long as the stream is open.
     * Each comes as "<size> <mime>\n" and the bytes. scrcpy's clipboard only
     * carries text. Android says when something was copied; then this looks at
     * its label and type, and reads it only when it's a picture. (A phone that
     * won't tell us is asked every other second instead.)
     */
    private fun clipImages(s: Socket) {
        val clipboard = runCatching { ShellClipboard() }.getOrElse { reply(s, "ERR ${it.message}"); return }
        reply(s, "OK")
        var open = true
        hangUpWhenClosed(s) { open = false }
        val copied = java.util.concurrent.Semaphore(0)
        val stopListening = clipboard.listen { copied.release() }
        if (stopListening == null) log("can't be told about copies; looking every 2 s")
        var last = runCatching { clipboard.description()?.timestamp }.getOrNull()    // not what was there already
        try { while (open) {
            // Woken by a copy. Otherwise only now and then, to see whether anyone still listens.
            if (stopListening == null) Thread.sleep(2000)
            else if (!copied.tryAcquire(60, java.util.concurrent.TimeUnit.SECONDS)) continue
            copied.drainPermits()
            val d = runCatching { clipboard.description() }.getOrNull() ?: continue
            if (d.timestamp == last) continue
            last = d.timestamp
            if (d.label == ClipImage.LABEL) continue            // it came from a computer
            if ((0 until d.mimeTypeCount).none { d.getMimeType(it).startsWith("image/") }) continue
            runCatching {
                val uri = clipboard.clip()?.getItemAt(0)?.uri?.takeIf { it.scheme == "content" } ?: error("no picture in it")
                // Some apps offer the picture a moment before it's fully written.
                var tries = 0
                val (mime, bytes) = run {
                    while (true) {
                        val r = runCatching { smaller(readContent(uri)) }
                        if (r.isSuccess || ++tries == 4) return@run r.getOrThrow()
                        Thread.sleep(700)
                    }
                    @Suppress("UNREACHABLE_CODE") error("")
                }
                s.getOutputStream().apply { write("${bytes.size} $mime\n".toByteArray()); write(bytes); flush() }
                log("copied picture sent: ${bytes.size} bytes")
            }.onFailure { log("copied picture not sent: $it") }
        } } finally { stopListening?.invoke() }
    }

    /** Reads another app's picture. Reading the clipboard is what gives us leave to. */
    private fun readContent(uri: android.net.Uri): ByteArray {
        val p = ProcessBuilder("content", "read", "--uri", uri.toString()).redirectErrorStream(false).start()
        val out = java.io.ByteArrayOutputStream()
        p.inputStream.use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val r = input.read(buf); if (r < 0) break
                out.write(buf, 0, r)
                if (out.size() > 40 * 1024 * 1024) { p.destroy(); error("too big") }
            }
        }
        if (out.size() == 0) error("nothing to read: " + p.errorStream.bufferedReader().readText().take(200))
        return out.toByteArray()
    }

    /**
     * Small pictures as they are; big ones as a JPEG of at most 2560 px, so pasting doesn't take minutes.
     * See-through ones as a PNG, which JPEG would fill in with black: bigger, so smaller in pixels if need be.
     */
    private fun smaller(raw: ByteArray): Pair<String, ByteArray> {
        val o = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        android.graphics.BitmapFactory.decodeByteArray(raw, 0, raw.size, o)
        val mime = o.outMimeType ?: error("not a picture")
        if (raw.size <= 600_000 && (mime == "image/png" || mime == "image/jpeg")) return mime to raw
        val b = Upright.decode(raw, 2560) ?: error("can't decode it")
        val out = java.io.ByteArrayOutputStream()
        if (seeThrough(b)) {
            var picture = b
            while (true) {
                out.reset()
                picture.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
                if (out.size() <= 2_000_000 || maxOf(picture.width, picture.height) <= 800) return "image/png" to out.toByteArray()
                picture = android.graphics.Bitmap.createScaledBitmap(picture, picture.width * 7 / 10, picture.height * 7 / 10, true)
            }
        }
        b.compress(android.graphics.Bitmap.CompressFormat.JPEG, 88, out)
        return "image/jpeg" to out.toByteArray()
    }

    /** Whether any of it really is: many a PNG could be, and isn't. */
    private fun seeThrough(b: android.graphics.Bitmap): Boolean {
        if (!b.hasAlpha()) return false
        val row = IntArray(b.width)
        for (y in 0 until b.height) {
            b.getPixels(row, 0, b.width, 0, y, b.width, 1)
            if (row.any { it ushr 24 < 250 }) return true
        }
        return false
    }

    /** A JPEG of about 128 px, decoded small from the start so a 50 MP photo costs little. */
    private fun preview(f: File): ByteArray? {
        val bitmap = when (f.extension.lowercase()) {
            "mp4", "mkv", "webm", "mov", "3gp", "avi" -> android.media.MediaMetadataRetriever().let { r ->
                // Fed the bytes ourselves: given a path, Android asks its media
                // provider, which needs an app around it, and we're a bare process.
                java.io.RandomAccessFile(f, "r").use { file ->
                    try {
                        r.setDataSource(object : android.media.MediaDataSource() {
                            override fun readAt(at: Long, into: ByteArray, offset: Int, size: Int): Int {
                                if (size == 0) return 0
                                file.seek(at)
                                return file.read(into, offset, size)
                            }
                            override fun getSize() = file.length()
                            override fun close() {}
                        })
                        r.getScaledFrameAtTime(-1, 0, 128, 128)
                    } finally { r.release() }
                }
            }
            "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "avif", "bmp", "dng" -> {
                val o = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
                android.graphics.BitmapFactory.decodeFile(f.path, o)
                o.inSampleSize = Integer.highestOneBit((maxOf(o.outWidth, o.outHeight) / 128).coerceAtLeast(1))
                o.inJustDecodeBounds = false
                android.graphics.BitmapFactory.decodeFile(f.path, o)?.let { b ->
                    val turn = runCatching { android.media.ExifInterface(f.path).let {
                        when (it.getAttributeInt(android.media.ExifInterface.TAG_ORIENTATION, 1)) { 3 -> 180f; 6 -> 90f; 8 -> 270f; else -> 0f }
                    } }.getOrDefault(0f)
                    if (turn == 0f) b else android.graphics.Bitmap.createBitmap(b, 0, 0, b.width, b.height,
                        android.graphics.Matrix().apply { postRotate(turn) }, true)
                }
            }
            else -> null
        } ?: return null
        return java.io.ByteArrayOutputStream().also { bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 70, it) }.toByteArray()
    }

    /**
     * Opens what a notification points to. Android only lets a *visible* app
     * do that, so the shell starts Bridge's invisible [OpenNotificationActivity],
     * which does it from there.
     */
    private fun openNotification(s: Socket, id: Int?) {
        if (id == null) { reply(s, "ERR no notification"); return }
        val p = ProcessBuilder("am", "start", "-n", "com.bonevane.bridge/.OpenNotificationActivity", "--ei", "id", "$id")
            .redirectErrorStream(true).start()
        val said = p.inputStream.bufferedReader().readText()
        reply(s, if (p.waitFor() == 0 && !said.contains("Error")) "OK opening" else "ERR couldn't open it")
    }

    /** TREE <dir>: every file below it, names relative to it. At most 20,000, else an error. */
    private fun tree(s: Socket, path: String) {
        val dir = inStorage(path)?.takeIf { it.isDirectory } ?: run { reply(s, "ERR not a folder in shared storage"); return }
        val out = StringBuilder("OK ${dir.path}\n")
        var n = 0
        val queue = ArrayDeque(listOf(dir))
        while (queue.isNotEmpty()) {
            for (f in queue.removeFirst().listFiles() ?: continue) {
                if (f == PARTIALS || '\t' in f.name || '\n' in f.name) continue
                // Links could lead out of shared storage, or round in circles.
                if (java.nio.file.Files.isSymbolicLink(f.toPath())) continue
                if (f.isDirectory) { queue.add(f); continue }
                if (++n > 20_000) { reply(s, "ERR more than 20,000 files; pick a smaller folder"); return }
                out.append("f\t").append(f.length()).append('\t').append(f.lastModified()).append('\t')
                    .append(f.path.removePrefix(dir.path + "/")).append('\n')
            }
        }
        out.append('\n')
        s.getOutputStream().write(out.toString().toByteArray()); s.getOutputStream().flush()
    }

    private const val MAX_APK = 200L * 1024 * 1024
    private const val MAX_PUSH = 4L * 1024 * 1024 * 1024

    @Volatile private var lastInstall = "none"

    private fun install(s: Socket, size: Long) {
        lastInstall = "running"
        if (size <= 0 || size > MAX_APK) { reply(s, "ERR size"); return }
        val apk = File("/data/local/tmp/bridge-update.apk")
        apk.outputStream().use { out ->
            val buf = ByteArray(64 * 1024)
            var left = size
            val input = s.getInputStream()
            while (left > 0) {
                val r = input.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                if (r < 0) { reply(s, "ERR short upload"); return }
                out.write(buf, 0, r); left -= r
            }
        }
        log("installing ${apk.length()} bytes")
        // Reply first: `pm install` kills the app process, and that process is the
        // one relaying this answer to the Mac, so a later reply would never arrive.
        // The app restarts itself through MY_PACKAGE_REPLACED (see BootReceiver).
        reply(s, "OK received ${apk.length()} bytes, installing")
        // --pkg: pm refuses anything that isn't Bridge, and Android itself
        // refuses a Bridge APK with a different signature. So this can only
        // ever update Bridge with a real Bridge build, never install something else.
        val p = ProcessBuilder("pm", "install", "-r", "--pkg", "com.bonevane.bridge", apk.absolutePath)
            .redirectErrorStream(true).start()
        val output = p.inputStream.bufferedReader().readText().trim()
        val code = p.waitFor()
        apk.delete()
        log(if (code == 0) "install ok: $output" else "install failed: $output")
        lastInstall = if (code == 0) "ok" else "failed: ${output.lines().lastOrNull { it.isNotBlank() } ?: "pm exit $code"}"
        if (code == 0) {
            // This process still runs the *old* code from an install directory
            // that no longer exists. Spawn a successor from the new APK before
            // leaving: we are already shell, so no adb bootstrap is needed, and
            // without this an update on cellular left the phone with no helper
            // until it next saw Wi-Fi or a cable. Same detached-launch recipe
            // as DaemonManager; the secret is passed on unchanged.
            val newApk = runCatching {
                ProcessBuilder("pm", "path", "com.bonevane.bridge").start()
                    .inputStream.bufferedReader().readLine()?.substringAfter("package:")?.trim()
            }.getOrNull()
            val secret = pairSecret
            if (!newApk.isNullOrEmpty()) {
                log("starting the new helper from $newApk")
                val cmd = "(BRIDGE_SECRET=$secret CLASSPATH=$newApk exec setsid app_process / " +
                    "com.bonevane.bridge.Daemon </dev/null >/data/local/tmp/bridge-daemon.out 2>&1) &"
                // A moment for the port to free up: the successor binds 5577 too.
                runCatching { ProcessBuilder("sh", "-c", "sleep 1; $cmd").start() }
            }
            log("exiting; the new helper takes over")
            System.exit(0)
        }
    }

    /**
     * A control-only scrcpy-server (video=false audio=false control=true) whose
     * single control socket is relayed to [s]. scrcpy's clipboard autosync then
     * works with no encoder running.
     *
     * Each CLIP gets its own server, ended when its socket closes. It used to be
     * "a new CLIP replaces the old", which with two users (the phone's own
     * clipboard watcher and a Mac's background sync) meant they kicked each
     * other out forever: a fresh JVM every few seconds, each one switching the
     * screen on (see power_on below).
     */
    private fun clip(s: Socket) {
        val jar = findJar() ?: run { reply(s, "ERR scrcpy jar not found"); return }
        // Must fit a *signed* 32-bit int: scrcpy does Integer.parseInt(scid, 16).
        val scid = "%08x".format((Math.random() * 0x7fffffff).toInt())
        val args = listOf(
            "app_process", "/", "com.genymobile.scrcpy.Server", SCRCPY_VERSION,
            "scid=$scid", "tunnel_forward=true", "video=false", "audio=false",
            // With video off the control socket is the *first* socket, and scrcpy
            // would prefix it with its 64-byte device-name header; we don't want that.
            "control=true", "send_dummy_byte=false", "send_device_meta=false",
            // scrcpy turns the screen on when its controller starts (power_on
            // defaults to true). Right for a mirroring session; for a silent
            // clipboard channel it lit the phone up in your pocket at every start.
            "power_on=false",
            "cleanup=false", "log_level=info"
        )
        val process = ProcessBuilder(args).apply {
            environment()["CLASSPATH"] = jar
            redirectErrorStream(true); redirectOutput(File("/data/local/tmp/clip.log"))
        }.start()
        log("clip channel $scid started")
        val ctl = connectLocal("scrcpy_$scid") ?: run { process.destroy(); reply(s, "ERR clip server"); return }
        reply(s, "OK")
        val t = Thread { pump(ctl.inputStream, s.getOutputStream()) }
        t.start()
        pump(s.getInputStream(), ctl.outputStream)
        runCatching { ctl.end() }; t.join(); process.destroy()
        log("clip channel ended")
    }

    private fun connectLocal(name: String): LocalSocket? {
        repeat(30) {
            runCatching {
                LocalSocket().apply { connect(LocalSocketAddress(name, LocalSocketAddress.Namespace.ABSTRACT)) }
            }.onSuccess { return it }
            Thread.sleep(100)
        }
        return null
    }

    /** The scrcpy jar sits next to the dumbpipe binary, wherever Android put our native libs. */
    private fun findJar(): String? {
        val apk = System.getenv("CLASSPATH") ?: return null
        val base = File(apk).parentFile ?: return null
        return listOf("lib/arm64", "lib/arm64-v8a").map { File(base, "$it/libscrcpy.so") }
            .firstOrNull { it.exists() }?.absolutePath
    }

    private fun pump(from: InputStream, to: OutputStream) {
        val buf = ByteArray(128 * 1024)
        runCatching {
            while (true) {
                val r = from.read(buf)
                if (r < 0) break
                to.write(buf, 0, r); to.flush()
            }
        }
    }

    private fun reply(s: Socket, line: String) {
        s.getOutputStream().write("$line\n".toByteArray()); s.getOutputStream().flush()
    }

    /** The pairing secret, from TicketProvider's shell-only `secret` column. */
    private fun secretFromApp(): String? {
        repeat(10) {
            val out = runCatching {
                ProcessBuilder("content", "query", "--uri", "content://com.bonevane.bridge.ticket/ticket", "--projection", "secret")
                    .redirectErrorStream(true).start().inputStream.bufferedReader().readText()
            }.getOrDefault("")
            Regex("""secret=([0-9a-f]{64})""").find(out)?.groupValues?.get(1)?.let { return it }
            Thread.sleep(500)
        }
        return null
    }

    private fun hmac(secret: String, message: String): String {
        val mac = javax.crypto.Mac.getInstance("HmacSHA256")
        mac.init(javax.crypto.spec.SecretKeySpec(secret.toByteArray(), "HmacSHA256"))
        return mac.doFinal(message.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    private fun nonce(): String = ByteArray(16).also { java.security.SecureRandom().nextBytes(it) }
        .joinToString("") { "%02x".format(it) }

    /**
     * One line, at most 64 KB: before the proof, anyone may send anything,
     * and an endless "line" must not run the helper out of memory.
     * (PUSH/INSTALL names and FIND words are far shorter.)
     */
    private fun readLine(input: InputStream): String? {
        // Bytes first, then UTF-8: byte-by-byte characters garbled every name
        // with an accent or a non-Latin letter in it.
        val line = java.io.ByteArrayOutputStream()
        while (true) {
            if (line.size() >= 64 * 1024) return null
            val c = runCatching { input.read() }.getOrElse { return null }
            if (c < 0) return if (line.size() == 0) null else line.toString("UTF-8")
            if (c == '\n'.code) return line.toString("UTF-8")
            line.write(c)
        }
    }

    private fun log(msg: String) {
        val ts = java.text.SimpleDateFormat("MM-dd HH:mm:ss", java.util.Locale.US).format(java.util.Date())
        runCatching { LOG.appendText("$ts $msg\n") }
        println("$ts $msg")
    }
}
