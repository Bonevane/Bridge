package com.bonevane.bridge

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.bonevane.bridge.ui.Actions
import com.bonevane.bridge.ui.BridgeScreen
import com.bonevane.bridge.ui.BridgeTheme
import com.bonevane.bridge.ui.Mode

/**
 * The one screen of the app. The layout lives in [BridgeScreen] (Compose,
 * Material 3); this class keeps the Android-side plumbing: intents, the
 * clipboard, permissions and the service.
 */
class MainActivity : ComponentActivity() {

    companion object {
        const val ACTION_AUTHORIZE = "com.bonevane.bridge.AUTHORIZE"
        const val ACTION_NEARBY = "com.bonevane.bridge.NEARBY"
        /** On screen right now: only then may the updater open Android's install confirmation directly. */
        @Volatile var visible = false
    }

    /// Permission state is read once per screen; granting happens in a system
    /// screen, so it has to be re-read when we come back or the list lies.
    private var accessState by mutableStateOf<List<Access>>(emptyList())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        handleIntent(intent)
        accessState = Access.all(this)

        setContent {
            BridgeTheme {
                BridgeScreen(screenActions(), versionName(), accessState)
            }
        }
    }

    /** What the screens' buttons do. Anything that waits for the helper runs on its own thread. */
    private fun screenActions() = Actions(
        setMode = ::setMode,
        copyTicket = ::copyTicket,
        getReady = {
            Thread {
                runCatching { DaemonManager.start(this) }
                    .onFailure { TunnelState.log("Couldn't get ready: ${it.message}") }
            }.start()
        },
        pause = {
            val policy = TunnelService.current?.policy
            Thread {
                if (policy != null) policy.pause(15) else DaemonManager.stop(this, force = true)
            }.start()
        },
        resume = {
            val policy = TunnelService.current?.policy
            Thread { policy?.resume() }.start()
        },
        turnDebuggingOff = { Thread { DaemonManager.stop(this, force = true) }.start() },
        stopEverything = {
            Thread {
                // USB debugging off ends the helper and the clipboard server
                // with it (they live in adbd's process group).
                TunnelState.log("Stop everything: ${DaemonManager.stop(this, force = true)}")
            }.start()
            // Android keeps Bridge's notification listener bound while access is
            // granted; let go of it until a mode is switched on again (setMode rebinds).
            runCatching { NotificationService.current?.requestUnbind() }
        },
        stopMirroring = { TunnelService.endMirroring(this) },
        setKeepReady = { on ->
            Prefs.setKeepReady(this, on)
            if (on) TunnelService.current?.policy?.maybeStart("setting turned on")
        },
        setAutostart = { Prefs.setAutostart(this, it) },
        statusNotificationSettings = {
            runCatching {
                startActivity(
                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, "tunnel")
                )
            }
        },
        shareLog = {
            // Straight into WhatsApp, email, notes…: the log is what gets sent
            // when something goes wrong.
            val send = Intent(Intent.ACTION_SEND)
                .setType("text/plain")
                .putExtra(Intent.EXTRA_SUBJECT, "Bridge log")
                .putExtra(Intent.EXTRA_TEXT, TunnelState.logText())
            runCatching { startActivity(Intent.createChooser(send, "Share the log")) }
        },
        newIdentity = ::newIdentity,
        grant = ::grantAccess,
        appInfo = { runCatching { startActivity(Access.appDetails(this)) } },
        openLink = { url -> runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) } },
    )

    override fun onPause() {
        visible = false
        super.onPause()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        accessState = Access.all(this)
        TunnelService.current?.ble?.let { runCatching { it.start() } }
    }

    override fun onResume() {
        super.onResume()
        visible = true
        Health.changed(this)
        accessState = Access.all(this)      // a permission may have just been granted
        // Bluetooth permission may have just been granted, here or in system
        // settings. Starting again is harmless if the link is already up.
        TunnelService.current?.ble?.let { runCatching { it.start() } }
        // Back from Xiaomi's Autostart screen, say: MIUI refused the listener
        // while Autostart was off and won't try again by itself. Not while
        // Bridge is Off: Stop everything let go of it on purpose.
        if (Prefs.wantRunning(this)) rebindNotificationListener()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
    }

    /**
     * Off / Nearby / Anywhere. Off stops the service outright (no Bluetooth, no
     * tunnel). Nearby runs the service with the tunnel off; Anywhere adds the
     * tunnel. The tunnel preference is set *before* the service starts so it
     * doesn't briefly come up in the previous mode.
     */
    private fun setMode(mode: Mode) {
        when (mode) {
            Mode.OFF -> TunnelService.stop(this)
            Mode.NEARBY -> { Prefs.setTunnelEnabled(this, false); TunnelService.setTunnel(this, false) }
            Mode.ANYWHERE -> { Prefs.setTunnelEnabled(this, true); TunnelService.setTunnel(this, true) }
        }
        if (mode != Mode.OFF) rebindNotificationListener()
    }

    /** The Mac's "Set up over USB" button opens the app with ACTION_START. */
    private fun handleIntent(intent: Intent?) {
        // This screen is exported (it's the launcher), so any app can send
        // these actions. Only obey them after a computer's Set Up Over USB has
        // armed them through the shell-only TicketProvider.
        val action = intent?.action
        val setupAction = action == TunnelService.ACTION_START || action == ACTION_NEARBY || action == ACTION_AUTHORIZE
        val armed = Prefs.shellArmedUntil(this) > System.currentTimeMillis()
        if (setupAction && !armed) TunnelState.log("Ignored $action: not sent by Set Up Over USB")
        val ok = setupAction && armed
        if ((ok && action == TunnelService.ACTION_START) || Prefs.wantRunning(this)) {
            TunnelService.start(this)
        }
        // Set Up Over USB needs a ticket, and only a running tunnel makes one,
        // so setup switches the tunnel on and switches it back to Nearby when
        // it's done (ACTION_NEARBY). The mode the user picked is untouched.
        if (ok && action == TunnelService.ACTION_START) TunnelService.setTunnel(this, true, remember = false)
        if (ok && action == ACTION_NEARBY && !Prefs.tunnelEnabled(this)) TunnelService.setTunnel(this, false, remember = false)
        if (ok && action == ACTION_AUTHORIZE) authorizeKey()
    }

    /**
     * Gets Bridge's own ADB key trusted by adbd. The Mac, over the cable, has
     * put adbd in TCP mode for a moment; connecting to it from here with the
     * legacy (non-TLS) protocol makes adbd show "Allow USB debugging?" for
     * this key. Once the user ticks it, every later wireless bootstrap works.
     */
    private fun authorizeKey() {
        Thread {
            TunnelState.log("Asking adbd to trust Bridge's key: tap Allow on the phone")
            runCatching {
                AdbClient("127.0.0.1", 5555, AdbKey.load(this)).use { it.connect(waitForUserMs = 120_000) }
            }.onSuccess {
                Prefs.setAdbKeyAuthorized(this, true)
                KeyKeeper.markUsed(this, null)
                TunnelState.log("adbd trusts Bridge's key now")
            }.onFailure {
                TunnelState.log("Key not accepted: ${it.message}")
            }
        }.start()
    }

    private fun rebindNotificationListener() {
        if (NotificationRelay.hasAccess(this)) runCatching {
            android.service.notification.NotificationListenerService.requestRebind(
                android.content.ComponentName(this, NotificationService::class.java))
        }
    }

    /// Asks for one permission: a runtime prompt where that applies, otherwise
    /// the settings screen that grants it.
    private fun grantAccess(item: Access) {
        val asked = Prefs.accessOpened(this, item.id)
        Prefs.setAccessOpened(this, item.id)
        val missing = item.runtimePermissions.filter {
            checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }
        // Refused twice, Android no longer shows its prompt, and the button
        // would do nothing: go to the settings screen instead.
        if (missing.isNotEmpty() && (!asked || missing.any { shouldShowRequestPermissionRationale(it) })) {
            requestPermissions(missing.toTypedArray(), 2)
            return
        }
        item.intent?.let { intent ->
            runCatching { startActivity(intent) }
                .recoverCatching { startActivity(item.fallback ?: throw it) }
                .onFailure { Toast.makeText(this, "Couldn't open that screen", Toast.LENGTH_SHORT).show() }
        }
    }

    private fun versionName(): String = runCatching {
        packageManager.getPackageInfo(packageName, 0).versionName ?: ""
    }.getOrDefault("")

    private fun currentTicket(): String? = TunnelState.ticket ?: Prefs.ticket(this)

    private fun copyTicket() {
        val ticket = currentTicket() ?: return
        // Ticket and pairing secret together: the Mac needs both, and the
        // copy-paste route is the only one that doesn't go over the cable.
        getSystemService(ClipboardManager::class.java)
            .setPrimaryClip(ClipData.newPlainText("Bridge ticket", "$ticket ${Prefs.pairSecret(this)}").apply {
                // Sensitive: Android then hides it in its "copied" preview and
                // keyboard suggestions (ClipDescription.EXTRA_IS_SENSITIVE, API 33).
                description.extras = android.os.PersistableBundle().apply {
                    putBoolean("android.content.extra.IS_SENSITIVE", true)
                }
            })
        Toast.makeText(this, "Copied. It works like a password, so keep it private.", Toast.LENGTH_LONG).show()
    }

    private fun newIdentity() {
        TunnelService.stop(this)
        Prefs.resetIdentity(this)
        TunnelState.ticket = null
        TunnelState.update("Stopped. New identity: set up over USB again.", ready = false)
    }
}
