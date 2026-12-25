package com.bonevane.bridge

import android.content.Context
import android.database.ContentObserver
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.SystemClock
import android.provider.Settings
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * The only door into adbd we allow ourselves: *wireless debugging*, for about a
 * second, on the phone's own loopback.
 *
 *   1. turn it on (adb_wifi_enabled, needs Wi-Fi; Android picks a random port)
 *   2. find the port with mDNS (`_adb-tls-connect._tcp`, advertised on this phone)
 *   3. connect over TLS with our already-authorized key, run the commands
 *   4. turn wireless debugging off again
 *
 * We deliberately never use `adb tcpip`: that leaves adbd listening on the
 * Wi-Fi for the whole session, and anyone on the network could make the
 * "Allow USB debugging?" dialog pop up. Wireless debugging is on only while
 * [withAdb] runs.
 *
 * No pairing code needed: adbd accepts a TLS client whose key it already trusts,
 * and ours was accepted the first time ("Always allow").
 */
object WifiBootstrap {
    private const val SERVICE_TYPE = "_adb-tls-connect._tcp"

    fun <T> withAdb(ctx: Context, block: (AdbClient) -> T): T {
        // Android only offers wireless debugging on Wi-Fi, so say so up front
        // rather than after a 25 s search that can't succeed. The message names
        // the two real ways forward; the Mac shows it verbatim.
        if (!wifiConnected(ctx)) {
            error("the phone's helper needs restarting, which needs Wi-Fi or a cable. " +
                  "Either turn Wi-Fi on for a moment, or plug the phone in and use Set Up Over USB.")
        }
        // Refused, it may still be on: you were asked to do it by hand. Then a
        // few seconds are plenty to find it.
        val refused = try { DebugSwitch.put(ctx, SETTING, 1); null } catch (e: DebugSwitch.Refused) { e }
        val question = NetworkQuestion(ctx)
        try {
            val port = discoverPort(ctx, timeoutSec = if (refused == null) 25 else 6, question)
                ?: throw refused ?: IllegalStateException("wireless debugging port not found (is Wi-Fi on?)")
            TunnelState.log("Wireless debugging on port $port")
            return AdbClient("127.0.0.1", port, AdbKey.load(ctx)).use {
                // Every connection tells KeyKeeper how the key is doing: a
                // success resets Android's expiry timer (and proves this network
                // is approved); a refusal means the key is gone.
                try {
                    it.connect()
                } catch (e: Exception) {
                    KeyKeeper.markFailure(ctx, e)
                    throw e
                }
                KeyKeeper.markUsed(ctx, KeyKeeper.currentWifi(ctx))
                if (refused == null) block(it) else {
                    // This connection is the shell, so it can do what we can't:
                    // USB debugging on first (adbd stops without either, and the
                    // helper with it), and wireless debugging off when we're done.
                    it.shell("[ \"$(settings get global adb_enabled)\" = 1 ] || { settings put global adb_enabled 1; sleep 1; }")
                    try { block(it) } finally {
                        runCatching {
                            it.shell("(exec setsid sh -c 'sleep 2; settings put global adb_wifi_enabled 0' " +
                                "</dev/null >/dev/null 2>&1) & sleep 1")
                        }
                    }
                }
            }
        } finally {
            question.close()
            if (refused == null) runCatching { DebugSwitch.put(ctx, SETTING, 0) }
                .onFailure { TunnelState.log("Couldn't turn wireless debugging off again: ${it.message}") }
        }
    }

    private const val SETTING = DebugSwitch.WIFI

    /**
     * Notices how "Allow wireless debugging on this network?" went, from the
     * setting alone. While it asks, Android puts the setting back to 0; Allow
     * makes it 1. MIUI (seen on Android 12) then makes it 0 again as the
     * question closes, though it does remember the network, so switching it on
     * once more is all it takes. Cancel leaves it at 0, which is no change.
     */
    private class NetworkQuestion(private val ctx: Context) : AutoCloseable {
        /** Some Androids tell apps 0 whatever it is; then there's nothing to go by. */
        private val readable = isOn()
        @Volatile private var askedAt = 0L
        @Volatile private var allowed = false
        private var retried = false

        private val observer = object : ContentObserver(null) {
            override fun onChange(selfChange: Boolean) {
                val now = SystemClock.elapsedRealtime()
                if (askedAt == 0L) { if (!isOn()) askedAt = now }
                else if (now - askedAt > 400) allowed = true     // sooner is Android's own doing, not a finger
            }
        }

        init {
            if (readable) ctx.contentResolver.registerContentObserver(Settings.Global.getUriFor(SETTING), false, observer)
        }

        private fun isOn() = Settings.Global.getInt(ctx.contentResolver, SETTING, 0) == 1

        /** Switches it on again if it was allowed and then dropped. True if it did, once. */
        fun retryIfDropped(): Boolean {
            if (!allowed || retried || isOn()) return false
            retried = true
            TunnelState.log("Android switched wireless debugging off right after it was allowed; switching it on again")
            return runCatching { DebugSwitch.put(ctx, SETTING, 1) }.isSuccess
        }

        override fun close() { if (readable) ctx.contentResolver.unregisterContentObserver(observer) }
    }

    private fun localAddresses(): Set<String> = runCatching {
        java.net.NetworkInterface.getNetworkInterfaces().toList()
            .flatMap { it.inetAddresses.toList() }
            .map { it.hostAddress?.substringBefore('%') ?: "" }
            .toSet()
    }.getOrDefault(emptySet())

    fun wifiConnected(ctx: Context): Boolean {
        val cm = ctx.getSystemService(android.net.ConnectivityManager::class.java) ?: return false
        return cm.allNetworks.any { n ->
            cm.getNetworkCapabilities(n)?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true
        }
    }

    /** Blocks until the phone's own wireless-debugging service shows up on mDNS. */
    private fun discoverPort(ctx: Context, timeoutSec: Long, question: NetworkQuestion): Int? {
        val nsd = ctx.getSystemService(NsdManager::class.java)
        val done = CountDownLatch(1)
        var port: Int? = null
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) {
                @Suppress("DEPRECATION")
                nsd.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onServiceResolved(resolved: NsdServiceInfo) {
                        // Only this phone's own adbd counts: a rogue advert on the
                        // Wi-Fi could otherwise steer the port (we connect to
                        // loopback regardless, so it could only make us fail,
                        // but there's no reason to let it).
                        val local = localAddresses()
                        val host = resolved.host?.hostAddress
                        if (host != null && host !in local) {
                            TunnelState.log("Ignored a wireless-debugging advert from $host")
                            return
                        }
                        port = resolved.port; done.countDown()
                    }
                    override fun onResolveFailed(info: NsdServiceInfo, code: Int) {
                        TunnelState.log("mDNS resolve failed: $code")
                    }
                })
            }
            override fun onServiceLost(info: NsdServiceInfo) {}
            override fun onDiscoveryStarted(type: String) {}
            override fun onDiscoveryStopped(type: String) {}
            override fun onStartDiscoveryFailed(type: String, code: Int) { TunnelState.log("mDNS start failed: $code"); done.countDown() }
            override fun onStopDiscoveryFailed(type: String, code: Int) {}
        }
        nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        fun deadline() = SystemClock.elapsedRealtime() + timeoutSec * 1000
        var until = deadline()
        while (!done.await(500, TimeUnit.MILLISECONDS) && SystemClock.elapsedRealtime() < until) {
            if (question.retryIfDropped()) until = deadline()
        }
        runCatching { nsd.stopServiceDiscovery(listener) }
        return port
    }
}
