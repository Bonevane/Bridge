package com.bonevane.bridge

import android.app.ActivityManager
import android.content.AttributionSource
import android.content.Context
import android.content.ContextWrapper
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.graphics.Point
import android.view.Display
import android.view.InputDevice
import android.view.InputEvent
import android.view.MotionEvent
import java.lang.reflect.Method
import java.util.concurrent.ConcurrentHashMap
import kotlin.system.exitProcess

/**
 * The hidden screen an app is on while it has its own window on a computer.
 *
 * scrcpy can make such a screen itself, but then it's gone the moment the video
 * stops, and the app with it. A dropped connection or a change of quality
 * restarts the video, so the app started over and a half-written message could
 * be lost. So the screen lives here, in a small process of its own, and scrcpy
 * only films it. The app notices nothing when the video comes and goes.
 *
 * Started by the helper: AppScreen <width> <height> <dpi> <close the app at the end: 1|0>.
 * Prints "screen <id> <clicks|no-clicks>", then "empty" if the app leaves it, and lives until its input closes, which also happens
 * when the helper dies. The input brings clicks for the app (see AppInput), and "share" before a video starts (see ScreenDoor).
 */
object AppScreen {
    /** Android checks that whoever asks is who they say: the shell user is this package. */
    private class ShellContext(base: Context) : ContextWrapper(base) {
        override fun getPackageName() = "com.android.shell"
        override fun getOpPackageName() = "com.android.shell"
        override fun getApplicationContext(): Context = this
        @androidx.annotation.RequiresApi(31)    // Android 11 has no such thing, and doesn't ask
        override fun getAttributionSource(): AttributionSource =
            AttributionSource.Builder(android.os.Process.myUid()).setPackageName("com.android.shell").build()
    }

    // DisplayManager's hidden flags, as scrcpy uses them.
    private const val SUPPORTS_TOUCH = 1 shl 6
    private const val ROTATES_WITH_CONTENT = 1 shl 7
    private const val DESTROY_CONTENT_ON_REMOVAL = 1 shl 8
    private const val TRUSTED = 1 shl 10
    private const val OWN_DISPLAY_GROUP = 1 shl 11
    private const val ALWAYS_UNLOCKED = 1 shl 12
    private const val TOUCH_FEEDBACK_DISABLED = 1 shl 13
    private const val OWN_FOCUS = 1 shl 14
    private const val DEVICE_DISPLAY_GROUP = 1 shl 15

    @JvmStatic
    fun main(args: Array<String>) {
        val (width, height, dpi) = args.take(3).map { it.toInt() }
        @Suppress("DEPRECATION") Looper.prepareMainLooper()
        val thread = Class.forName("android.app.ActivityThread").getMethod("systemMain").invoke(null)!!
        val context = ShellContext(thread.javaClass.getMethod("getSystemContext").invoke(thread) as Context)

        var flags = DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC or DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION or
            DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY or SUPPORTS_TOUCH or ROTATES_WITH_CONTENT
        if (args[3] == "1") flags = flags or DESTROY_CONTENT_ON_REMOVAL
        if (android.os.Build.VERSION.SDK_INT >= 33) flags = flags or TRUSTED or OWN_DISPLAY_GROUP or ALWAYS_UNLOCKED or TOUCH_FEEDBACK_DISABLED
        if (android.os.Build.VERSION.SDK_INT >= 34) flags = flags or OWN_FOCUS or DEVICE_DISPLAY_GROUP

        // A screen needs somewhere to draw, or Android treats it as switched
        // off. Nobody looks at these pictures; scrcpy takes its own.
        val frames = HandlerThread("frames").apply { start() }
        val sink = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 2)
        sink.setOnImageAvailableListener({ runCatching { it.acquireLatestImage()?.close() } }, Handler(frames.looper))

        val manager = DisplayManager::class.java.getDeclaredConstructor(Context::class.java)
            .apply { isAccessible = true }.newInstance(context)
        val screen = manager.createVirtualDisplay("Bridge app", width, height, dpi, sink.surface, flags)
        val clicks = runCatching { Clicks(screen.display) }.getOrNull()
        println("screen ${screen.display.displayId} ${if (clicks != null) "clicks" else "no-clicks"}")
        System.out.flush()

        // A video takes the picture from here; without one it goes nowhere again.
        val door = ScreenDoor { screen.surface = it ?: sink.surface }

        stayAwake(context, screen.display.displayId)
        watchForEmpty(screen.display.displayId)

        Thread {
            runCatching {
                while (true) {
                    val line = readlnOrNull() ?: break
                    if (line == "share") {
                        runCatching { ScreenDoor.announce(screen.display.displayId, door, if (android.os.Build.VERSION.SDK_INT >= 31) context.attributionSource else null) }
                            .onSuccess { println("shared") }.onFailure { println("not shared: ${it.cause ?: it}") }
                        System.out.flush()
                        continue
                    }
                    runCatching { clicks?.deliver(line) }.onFailure { println("can't click: ${it.cause ?: it}") }
                }
            }
            // Empty it first. Android once kept a removed screen on its books,
            // with Settings on it, until the phone's next restart.
            if (args[3] == "1") runCatching { closeTasks(screen.display.displayId) }
            screen.release()
            exitProcess(0)
        }.start()
        Looper.loop()
    }

    /** Puts clicks and scrolling onto [screen], as a finger or a mouse would. */
    private class Clicks(private val screen: Display) {
        private val manager: Any
        private val inject: Method
        private val setDisplay = InputEvent::class.java.getMethod("setDisplayId", Int::class.javaPrimitiveType)
        private var downAt = 0L
        private var last: MotionEvent.PointerCoords? = null       // where the finger is, while it's down

        init {
            // It moved to a class of its own in Android 14.
            val type = runCatching { Class.forName("android.hardware.input.InputManagerGlobal") }
                .getOrElse { android.hardware.input.InputManager::class.java }
            manager = type.getMethod("getInstance").invoke(null)!!
            inject = type.getMethod("injectInputEvent", InputEvent::class.java, Int::class.javaPrimitiveType)
        }

        fun deliver(line: String) {
            val f = line.split(' ')
            when (f[0]) {
                "T" -> {
                    val action = f[1].toInt()
                    val mouse = f[2] == "1"
                    val at = place(f.subList(3, 7), lenient = action == MotionEvent.ACTION_UP) ?: return
                    at.pressure = f[7].toFloat()
                    if (action == MotionEvent.ACTION_DOWN) { release(); downAt = SystemClock.uptimeMillis() }
                    if (!mouse) last = if (action == MotionEvent.ACTION_UP) null else at
                    send(action, at, mouse)
                }
                "S" -> {
                    val at = place(f.subList(1, 5), lenient = false) ?: return
                    at.setAxisValue(MotionEvent.AXIS_HSCROLL, f[5].toFloat())
                    at.setAxisValue(MotionEvent.AXIS_VSCROLL, f[6].toFloat())
                    send(MotionEvent.ACTION_SCROLL, at, mouse = true)
                }
                "END" -> release()
            }
        }

        /** The computer went away with the button still down: don't leave the app holding it. */
        private fun release() {
            last?.let { send(MotionEvent.ACTION_CANCEL, it, mouse = false) }
            last = null
        }

        /** From the video's size to the screen's. Null while the two are turned differently. */
        private fun place(f: List<String>, lenient: Boolean): MotionEvent.PointerCoords? {
            val (x, y, w, h) = f.map { it.toFloat() }
            if (w <= 0 || h <= 0) return null
            val size = Point()
            @Suppress("DEPRECATION") screen.getRealSize(size)
            if (!lenient && (w > h) != (size.x > size.y)) return null
            return MotionEvent.PointerCoords().apply { this.x = x * size.x / w; this.y = y * size.y / h; this.size = 1f }
        }

        private fun send(action: Int, at: MotionEvent.PointerCoords, mouse: Boolean) {
            val who = MotionEvent.PointerProperties().apply {
                id = 0
                toolType = if (mouse) MotionEvent.TOOL_TYPE_MOUSE else MotionEvent.TOOL_TYPE_FINGER
            }
            val source = if (mouse) InputDevice.SOURCE_MOUSE else InputDevice.SOURCE_TOUCHSCREEN
            val now = SystemClock.uptimeMillis()
            val event = MotionEvent.obtain(if (mouse) now else downAt, now, action, 1, arrayOf(who), arrayOf(at), 0, 0, 1f, 1f, 0, 0, source, 0)
            setDisplay.invoke(event, screen.displayId)
            inject.invoke(manager, event, 0)                      // 0: don't wait for the app
            event.recycle()
        }
    }

    /**
     * The phone's power button (or its timeout) puts this screen to sleep too,
     * and an app on a sleeping screen ignores every touch. This screen sleeps
     * and wakes apart from the phone's own, so waking it leaves the phone dark.
     */
    private fun stayAwake(context: Context, display: Int) {
        // Hidden methods; a phone without them just keeps the old behaviour.
        val power = context.getSystemService(PowerManager::class.java)
        val int = Int::class.javaPrimitiveType
        val isAwake = runCatching { PowerManager::class.java.getMethod("isInteractive", int) }.getOrNull()
        val wake = runCatching {
            PowerManager::class.java.getMethod("wakeUp", Long::class.javaPrimitiveType, int, String::class.java, int)
        }.getOrNull()
        if (isAwake == null || wake == null) { println("can't keep it awake here"); return }
        Thread {
            runCatching {
                while (true) {
                    if (isAwake.invoke(power, display) == false) {
                        wake.invoke(power, SystemClock.uptimeMillis(), WAKE_REASON_APPLICATION, "bridge:app-window", display)
                    }
                    Thread.sleep(700)
                }
            }.onFailure { println("can't keep it awake: ${it.cause ?: it}") }
        }.apply { isDaemon = true }.start()
    }

    /**
     * Says "empty" once the app was here and isn't any more: it closed itself
     * (the back button, a crash), or you opened it on the phone, which takes it
     * from here. What's left is a black picture.
     */
    private fun watchForEmpty(display: Int) {
        Thread {
            runCatching {
                var seen = false
                var missing = 0
                while (true) {
                    val here = tasksOn(display).isNotEmpty()
                    if (here) { seen = true; missing = 0 } else if (seen) missing++
                    // Not at once: an app may close one page before it opens the next.
                    if (missing == 3) { println("empty"); System.out.flush(); return@runCatching }
                    Thread.sleep(700)
                }
            }.onFailure { println("can't tell when the app leaves: ${it.cause ?: it}") }
        }.apply { isDaemon = true }.start()
    }

    // Hidden, as most things about other apps' tasks.
    private val taskManager by lazy { Class.forName("android.app.ActivityTaskManager").getMethod("getInstance").invoke(null)!! }
    private val getTasks by lazy {
        val int = Int::class.javaPrimitiveType
        val bool = Boolean::class.javaPrimitiveType
        taskManager.javaClass.getMethod("getTasks", int, bool, bool, int)
    }

    /** The ids of the tasks on [display]. */
    private fun tasksOn(display: Int): List<Int> =
        if (android.os.Build.VERSION.SDK_INT >= 33)
            (getTasks.invoke(taskManager, 10, false, false, display) as List<*>).filterIsInstance<ActivityManager.RunningTaskInfo>().map { it.taskId }
        else (stacksOn.invoke(taskService, display) as List<*>).flatMap { stack ->
            (stack!!.javaClass.getField(if (android.os.Build.VERSION.SDK_INT >= 31) "childTaskIds" else "taskIds").get(stack) as IntArray).toList()
        }

    // Android 11 and 12 can't list one screen's tasks, only its stacks, which hold them.
    private val taskService by lazy { Class.forName("android.app.ActivityTaskManager").getMethod("getService").invoke(null)!! }
    private val stacksOn by lazy {
        val name = if (android.os.Build.VERSION.SDK_INT >= 31) "getAllRootTaskInfosOnDisplay" else "getAllStackInfosOnDisplay"
        taskService.javaClass.getMethod(name, Int::class.javaPrimitiveType)
    }

    /** Closes what's on [display], and gives it up to a second to be gone. */
    private fun closeTasks(display: Int) {
        val remove = taskService.javaClass.getMethod("removeTask", Int::class.javaPrimitiveType)
        for (i in 0 until 10) {
            val left = tasksOn(display).ifEmpty { return }
            if (i == 0) left.forEach { remove.invoke(taskService, it) }
            Thread.sleep(100)
        }
    }

    private const val WAKE_REASON_APPLICATION = 2
}

/** The helper's side: one screen per app, kept for a while after its video ends. */
internal class AppScreens(private val log: (String) -> Unit) {
    class Screen(val app: String, val id: Int, val spec: String, private val process: Process, val takesClicks: Boolean) {
        var users = 0
        var leftAt = 0L
        /** Ends each video of this screen. */
        val videos: MutableSet<() -> Unit> = ConcurrentHashMap.newKeySet()
        val alive get() = process.isAlive
        /** A click or scroll for the app (see AppInput). */
        @Synchronized
        fun click(line: String) {
            runCatching { process.outputStream.apply { write("$line\n".toByteArray()); flush() } }
        }
        private val shared = java.util.concurrent.SynchronousQueue<Boolean>()
        /** Whether a video can take the picture straight from the screen. Asked each time: the app may have restarted. */
        @Synchronized
        fun share(): Boolean {
            click("share")
            return shared.poll(2, java.util.concurrent.TimeUnit.SECONDS) == true
        }
        fun answered(ok: Boolean) { shared.offer(ok, 1, java.util.concurrent.TimeUnit.SECONDS) }
        fun close() { runCatching { process.outputStream.close() } }
    }

    class Full : Exception("$LIMIT apps are open already")

    private val screens = ConcurrentHashMap<String, Screen>()
    /** Apps that left their screen by themselves, until they're opened again. */
    private val gone = ConcurrentHashMap.newKeySet<String>()

    /** Whether [app] closed itself or went to the phone's own screen: no use starting it again. */
    fun hasLeft(app: String) = app in gone

    private fun appLeft(id: Int, app: String) {
        val screen = synchronized(this) {
            val s = screens[app]?.takeIf { it.id == id } ?: return
            gone += app
            drop(s, "the app left it")
            s
        }
        screen.videos.toList().forEach { end -> runCatching { end() } }
    }

    /**
     * The screen for [app], and whether the app is still on it from before.
     * [spec] is "<width>x<height>/<dpi>". Null if this phone won't make one.
     * Throws [Full] when as many apps as allowed are being shown already, on
     * whichever computers.
     */
    @Synchronized
    fun join(app: String, spec: String): Pair<Screen, Boolean>? {
        gone -= app
        val shownOn = displaysOf(app)
        screens[app]?.let { s ->
            if (s.alive && s.spec == spec) {
                s.users++
                return s to (s.id in shownOn)
            }
            s.close(); screens.remove(app)
        }
        if (screens.values.count { it.alive && it.users > 0 } >= LIMIT) throw Full()
        // Screens nobody is watching right now make way, the longest left first.
        while (screens.size >= LIMIT) {
            drop(screens.values.filter { it.users == 0 }.minByOrNull { it.leftAt } ?: break, "another app needs its place")
        }
        // Open on the phone already? Then it's only borrowed, and goes back at the end.
        val screen = open(app, spec, closeAtEnd = 0 !in shownOn) ?: return null
        screen.users = 1
        screens[app] = screen
        return screen to false
    }

    /** The video ended. The computer may be back in a moment, so keep the screen for now. */
    @Synchronized
    fun leave(screen: Screen) {
        screen.users--
        if (screen.users > 0) return
        screen.leftAt = System.nanoTime()
        val left = screen.leftAt
        Thread {
            Thread.sleep(KEEP_MS)
            synchronized(this) {
                if (screen.users == 0 && screen.leftAt == left) drop(screen, "nobody came back for it")
            }
        }.apply { isDaemon = true }.start()
    }

    /** The window was closed on purpose: no need to wait. [app] null: all that aren't in use. */
    fun close(app: String?): Int {
        // Its video may take a moment to notice that the computer hung up.
        for (i in 0 until 12) {
            if (screens.values.none { (app == null || it.app == app) && it.users > 0 }) break
            Thread.sleep(250)
        }
        synchronized(this) {
            val done = screens.values.filter { (app == null || it.app == app) && it.users == 0 }
            done.forEach { drop(it, "its window was closed") }
            return done.size
        }
    }

    private fun drop(screen: Screen, why: String) {
        screens.remove(screen.app, screen)
        screen.close()
        log("closed the screen of ${screen.app}: $why")
    }

    private fun open(app: String, spec: String, closeAtEnd: Boolean): Screen? = runCatching {
        val (w, h, dpi) = Regex("(\\d+)x(\\d+)/(\\d+)").matchEntire(spec)!!.destructured
        // CLASSPATH comes from our own environment: this same app.
        val p = ProcessBuilder("app_process", "/", "com.bonevane.bridge.AppScreen", w, h, dpi, if (closeAtEnd) "1" else "0")
            .redirectErrorStream(true).start()
        val output = p.inputStream.bufferedReader()
        val timer = Thread { runCatching { Thread.sleep(6_000); p.destroy() } }.apply { isDaemon = true; start() }
        var id: Int? = null
        var clicks = false
        val said = StringBuilder()
        while (id == null) {
            val line = output.readLine() ?: break
            val answer = Regex("screen (\\d+) (clicks|no-clicks)").matchEntire(line.trim())?.groupValues
            id = answer?.get(1)?.toInt()
            clicks = answer?.get(2) == "clicks"
            if (id == null && said.length < 500) said.append(line).append(" | ")
        }
        timer.interrupt()
        if (id == null) error("it said: $said")
        val screen = Screen(app, id, spec, p, clicks)
        // Keep reading, so it never blocks on something it wants to say.
        Thread {
            runCatching {
                while (true) {
                    val line = output.readLine() ?: break
                    when {
                        line.trim() == "empty" -> appLeft(id, app)
                        line.trim() == "shared" -> screen.answered(true)
                        line.startsWith("not shared") -> { log("screen $id: $line"); screen.answered(false) }
                        line.startsWith("can't") -> log("screen $id: $line")
                    }
                }
            }
        }.apply { isDaemon = true }.start()
        log("made screen $id for $app ($spec, ${if (closeAtEnd) "closes with it" else "goes back to the phone"})")
        screen
    }.onFailure { log("couldn't make a screen for $app: $it") }.getOrNull()

    /** Which screens [app] is on, in front or in the background. 0 is the phone's own. */
    private fun displaysOf(app: String): Set<Int> = runCatching {
        val p = ProcessBuilder("am", "stack", "list").redirectErrorStream(true).start()
        parseDisplays(p.inputStream.bufferedReader().readText(), app)
    }.getOrDefault(emptySet())

    companion object {
        /** Apps in windows of their own at a time. Each is a screen and a video more for the phone. */
        private const val LIMIT = 2

        /** Computers try to reconnect for two minutes. */
        private const val KEEP_MS = 150_000L

        fun parseDisplays(stackList: String, app: String): Set<Int> {
            val found = mutableSetOf<Int>()
            var display = 0
            val task = Regex("taskId=\\d+: " + Regex.escape(app) + "/")
            for (line in stackList.lineSequence()) {
                Regex("displayId=(\\d+)").find(line)?.let { display = it.groupValues[1].toInt() }
                if (task.containsMatchIn(line)) found += display
            }
            return found
        }
    }
}
