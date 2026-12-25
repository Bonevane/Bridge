package com.bonevane.bridge

import android.content.Context
import android.database.ContentObserver
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The user's choice for what happens between sessions (Prefs.keepReady):
 *
 *  - off (default): USB debugging goes off at Disconnect; nothing to do here
 *    except honour a "pause" (which is just lock-down with a timer).
 *  - on: keep the phone ready. Whenever Wi-Fi is available and the daemon is
 *    not running (after a reboot, after a pause), start it. Once running it
 *    survives moving to cellular, so Connect works anywhere.
 *
 * "Pause for banking" (button, Quick Settings tile, Mac menu): USB debugging
 * off for N minutes. With keepReady on, it resumes by itself afterwards (needs
 * Wi-Fi at that moment); with keepReady off, it simply stays off.
 *
 * Lives inside the tunnel service, so it runs as long as the tunnel does.
 */
class ReadyPolicy(private val ctx: Context) {
    private val cm = ctx.getSystemService(ConnectivityManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val starting = AtomicBoolean(false)

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) { maybeStart("Wi-Fi available") }
    }

    @Volatile private var lastTry = 0L
    @Volatile private var lastFailure: Long? = null
    private val checking = AtomicBoolean(false)
    private val resumeLater = Runnable { resume() }

    /** You switched wireless debugging on because Android wouldn't let Bridge: go on from there. */
    private val byHand = object : ContentObserver(main) {
        override fun onChange(selfChange: Boolean) {
            if (!Prefs.needsWirelessDebugging(ctx)) return
            main.postDelayed({ if (Prefs.needsWirelessDebugging(ctx)) maybeStart("wireless debugging changed", asked = true) }, 1_500)
        }
    }

    companion object {
        /** Lock down this long after the Mac goes quiet (it may have crashed). */
        const val IDLE_LOCKDOWN_MS = 10 * 60_000L
        private const val RETRY_REVIVE_MS = 10 * 60_000L
    }

    fun start() {
        scheduleWatchdog()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            .build()
        cm.registerNetworkCallback(request, callback)
        ctx.contentResolver.registerContentObserver(Settings.Global.getUriFor(DebugSwitch.WIFI), false, byHand)
        scheduleResumeCheck()
    }

    fun stop() {
        runCatching { cm.unregisterNetworkCallback(callback) }
        ctx.contentResolver.unregisterContentObserver(byHand)
        main.removeCallbacksAndMessages(null)
    }

    val isPaused: Boolean get() = Prefs.pausedUntil(ctx) > System.currentTimeMillis()

    fun pause(minutes: Int): String {
        Prefs.setPausedUntil(ctx, System.currentTimeMillis() + minutes * 60_000L)
        val stopped = DaemonManager.stop(ctx, force = true)
        if (stopped.startsWith("couldn't")) return stopped
        val resume = if (Prefs.keepReady(ctx)) "back in $minutes min" else "stays off"
        TunnelState.log("Paused for $minutes min (USB debugging off, $resume)")
        scheduleResumeCheck()
        return "paused $minutes min, USB debugging off ($resume)"
    }

    fun resume() {
        Prefs.setPausedUntil(ctx, 0)
        main.removeCallbacks(resumeLater)
        TunnelState.log("Pause ended")
        maybeStart("resume")
    }

    /** Starts the daemon in the background if the setting says so and it's possible. */
    fun maybeStart(reason: String, asked: Boolean = false) {
        if ((!Prefs.keepReady(ctx) && !asked) || isPaused || !AdbToggle.isGranted(ctx) || Prefs.keyLost(ctx)) return
        // A helper left over from before an app update still runs the old
        // code, from an install folder that no longer exists: it answers, but
        // mirroring through it fails. Replace it rather than count it as ready.
        if (DaemonManager.isDaemonAlive() && !DaemonManager.isStale(ctx)) return
        // Android wants wireless debugging switched on by hand: [byHand] notices
        // that. Until then, looking for it every minute is wasted battery.
        if (reason == "watchdog" && Prefs.needsWirelessDebugging(ctx) &&
            SystemClock.elapsedRealtime() - lastTry < 60 * 60_000L) return
        if (!starting.compareAndSet(false, true)) return
        lastTry = SystemClock.elapsedRealtime()
        Thread {
            try {
                TunnelState.log("Getting ready ($reason)")
                DaemonManager.start(ctx)
                lastFailure = null
            } catch (e: Exception) {
                lastFailure = SystemClock.elapsedRealtime()
                TunnelState.log("Not ready yet: ${e.message}")
            } finally {
                starting.set(false)
            }
        }.start()
    }

    /** Every minute that the phone is awake (this doesn't wake it), away from the main thread: it asks the helper. */
    private fun scheduleWatchdog() {
        main.postDelayed(object : Runnable {
            override fun run() {
                if (checking.compareAndSet(false, true)) Thread {
                    try { check() } catch (e: Exception) { TunnelState.log("The regular check failed: $e") } finally { checking.set(false) }
                }.start()
                main.postDelayed(this, 60_000)
            }
        }, 60_000)
    }

    private fun check() {
        // Revive anything that has quietly died. The helper is a plain
        // shell process: Android can reap it at any time, and nothing
        // else would bring it back while "keep ready" is on.
        TunnelService.current?.clipboard?.start()
        if (mayRevive()) maybeStart("watchdog")
        // Bridge's ADB key lapses if unused; renew it when it's due
        // (KeyKeeper decides), and re-check everything the screen and
        // the computers show as problems (some are time-based).
        KeyKeeper.maybeRenew(ctx)
        Health.changed(ctx)
        Report.retry(ctx)
        Updater.check(ctx, manual = false)      // once a day at most, if allowed
        // If the Mac disappears mid-session (crash, closed laptop, lost network)
        // nothing else would turn USB debugging off again.
        val macNearby = TunnelService.current?.ble?.connected == true
        if (!Prefs.keepReady(ctx) && !isPaused && AdbToggle.isEnabled(ctx) && !macNearby &&
            !TunnelState.macActive(IDLE_LOCKDOWN_MS) && DaemonManager.isDaemonAlive()) {
            TunnelState.log("No Mac for 10 minutes: turning USB debugging off")
            DaemonManager.stop(ctx, force = true)
        }
    }

    /**
     * Starting the helper switches wireless debugging on for a moment. By itself
     * that's only fine where it has worked before (elsewhere Android would ask
     * about the network), not again right after it failed, and not if you turned USB debugging off.
     */
    private fun mayRevive(): Boolean =
        (lastFailure?.let { SystemClock.elapsedRealtime() - it > RETRY_REVIVE_MS } ?: true) && AdbToggle.isEnabled(ctx) &&
            KeyKeeper.currentWifi(ctx) in Prefs.goodNetworks(ctx)

    private fun scheduleResumeCheck() {
        main.removeCallbacks(resumeLater)       // only this: the minute check lives on the same handler
        val delay = Prefs.pausedUntil(ctx) - System.currentTimeMillis()
        if (delay > 0) main.postDelayed(resumeLater, delay + 500)
    }
}
