package com.bonevane.bridge

import android.os.Handler
import android.os.Looper
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList

/**
 * In-memory state shared by the service, the screen and the ticket provider
 * (they all live in the same app process).
 */
object TunnelState {
    @Volatile var running = false
    /** The internet tunnel specifically; Bluetooth runs independently of it. */
    @Volatile var tunnelOn = false
    @Volatile var ready = false
    @Volatile var status = "Stopped"
    @Volatile var ticket: String? = null
    /** A computer is linked (verified) over Bluetooth right now. */
    @Volatile var macLinked = false
        set(value) { if (field != value) { field = value; notifyListeners() } }

    /** Every computer linked right now, by name ("Bonevane's MacBook Pro", "PC"). */
    @Volatile var linkedComputers: List<String> = emptyList()
        set(value) { if (field != value) { field = value; notifyListeners() } }

    /** Video streams open right now: more than zero means a computer is mirroring. */
    val videoStreams = java.util.concurrent.atomic.AtomicInteger(0)
    /** Who asked for the last session (sent with START), for "Mirroring to …". */
    @Volatile var sessionBy: String = ""

    /** When "Stop mirroring" was last pressed on the phone (uptime clock), 0 = not since the last START. */
    @Volatile var userStoppedAt = 0L
    val stoppedByUser: Boolean
        get() = userStoppedAt != 0L && android.os.SystemClock.elapsedRealtime() - userStoppedAt < 3 * 60_000

    val mirroring: Boolean get() = videoStreams.get() > 0

    /** The phone's own Bluetooth is switched off, so no computer can link. */
    @Volatile var bluetoothOff = false
        set(value) { if (field != value) { field = value; notifyListeners() } }

    /**
     * How Android's "Allow USB debugging?" for Bridge's own key is going, for
     * this screen and the computer that's setting up: "asking", "again" (it was
     * allowed, but only for once), "once" (and so it stayed), "refused", or "".
     */
    @Volatile var keyAsk = ""
        set(value) { if (field != value) { field = value; notifyListeners() } }

    /** When the Mac last said anything, and how many streams it has open now. */
    @Volatile var lastMacContact = 0L
    val openStreams = java.util.concurrent.atomic.AtomicInteger(0)

    fun macSeen() { lastMacContact = System.currentTimeMillis() }

    /** True while the Mac is actively using a stream, or spoke in the last [ms]. */
    fun macActive(ms: Long): Boolean =
        openStreams.get() > 0 || System.currentTimeMillis() - lastMacContact < ms

    private val lines = ArrayDeque<String>()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private val main = Handler(Looper.getMainLooper())

    fun update(status: String, ready: Boolean) {
        this.status = status
        this.ready = ready
        notifyListeners()
    }

    private val CLOCK = DateTimeFormatter.ofPattern("MM-dd HH:mm:ss", Locale.ROOT)
    private val TICKET = Regex("endpoint[a-z0-9]{20,}")

    fun log(raw: String) {
        // dumbpipe prints the ticket when it starts; it's half of what gets a
        // computer in, so it stays out of the log (people paste logs).
        val line = raw.replace(TICKET, "endpoint… (hidden)")
        android.util.Log.i("Bridge", line) // also visible via `adb logcat -s Bridge`
        synchronized(lines) {
            lines.addLast("${LocalDateTime.now().format(CLOCK)} $line")
            while (lines.size > 200) lines.removeFirst()
        }
        notifyListeners()
    }

    fun logText(): String = synchronized(lines) { lines.joinToString("\n") }

    fun addListener(l: () -> Unit) { listeners.add(l) }
    fun removeListener(l: () -> Unit) { listeners.remove(l) }

    fun notifyListeners() {
        main.post { listeners.forEach { it() } }
    }
}
