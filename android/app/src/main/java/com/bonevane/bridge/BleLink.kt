package com.bonevane.bridge

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.ParcelUuid
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/**
 * The short-range half of Bridge: notifications and clipboard over Bluetooth LE,
 * so the Mac doesn't have to hold an internet tunnel open all day just to carry
 * a few hundred bytes.
 *
 * The phone is the peripheral: it advertises a Bridge service and pushes
 * messages to every computer that has subscribed and passed the handshake;
 * a Mac and a PC can be linked at the same time. The Mac's characteristics
 * require encryption, so only a *bonded* (paired) Mac can read your
 * notifications; the PC's door is unbonded but AES-GCM encrypted (see TX_PLAIN).
 *
 * What this can and can't do:
 *  - notifications phone → Mac: needs no privileges at all
 *  - clipboard Mac → phone: a normal app may *write* the clipboard in the background
 *  - clipboard phone → Mac: impossible here. Android 10+ only lets the focused
 *    app or the keyboard *read* the clipboard, so that direction still needs the
 *    shell daemon (see ControlProxy's CLIP stream).
 */
class BleLink(private val context: Context) {

    companion object {
        val SERVICE: UUID = UUID.fromString("b71d0001-5c8f-4b1e-9a3a-3f1f0a7c9e11")
        /** Phone → Mac, by notification. */
        val TX: UUID = UUID.fromString("b71d0002-5c8f-4b1e-9a3a-3f1f0a7c9e11")
        /** Mac → phone, by write. */
        val RX: UUID = UUID.fromString("b71d0003-5c8f-4b1e-9a3a-3f1f0a7c9e11")
        /**
         * The second door, for Windows: the same protocol over characteristics
         * with *no* link-layer encryption requirement, so no Bluetooth bond is
         * needed. Instead, once the handshake has passed, every message is
         * AES-GCM encrypted with a key derived from the pairing secret and the
         * two handshake nonces (see [Pairing.sessionKey]). Windows' bond store
         * proved too unreliable with Android as a peripheral; the Mac keeps
         * using the bonded pair above, unchanged.
         */
        val TX_PLAIN: UUID = UUID.fromString("b71d0004-5c8f-4b1e-9a3a-3f1f0a7c9e11")
        val RX_PLAIN: UUID = UUID.fromString("b71d0005-5c8f-4b1e-9a3a-3f1f0a7c9e11")
        private val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        const val TYPE_NOTIFICATION: Byte = 1
        const val TYPE_CLIPBOARD: Byte = 2
        /** Proof the link is alive: the Mac reconnects if these stop arriving. */
        const val TYPE_PING: Byte = 3
        /** What the phone can currently do, so the Mac can say so plainly. */
        const val TYPE_STATUS: Byte = 4
        /** The Mac asking for something, e.g. "tunnel on". */
        const val TYPE_COMMAND: Byte = 5
        /**
         * The pairing handshake: "challenge <nonce>" from the phone, then
         * "ok <hmac>" once the Mac has answered. Nothing else is sent, and no
         * command is obeyed, until this has completed. Bonding proves the
         * other device is *a* device you've paired with; this proves it is
         * *your Mac*, the one that knows the pairing secret.
         */
        const val TYPE_AUTH: Byte = 6
        /** An app's icon, on request: "<package>\t<base64 PNG>". Cached by the receiver. */
        const val TYPE_ICON: Byte = 7
        /** A mirrored notification left the phone: "<id>". The computer removes its copy. */
        const val TYPE_REMOVED: Byte = 8
        /** Now Playing, see [MediaRelay]: tab-separated key=value pairs, or "state=none". */
        const val TYPE_MEDIA: Byte = 9
        /** Album art for Now Playing: "<key>\t<base64 JPEG>". */
        const val TYPE_ART: Byte = 10
        /** Authenticator codes, in answer to "codes": see [Codes.authenticator]. */
        const val TYPE_CODES: Byte = 11
        /** The lock screen's wallpaper, in answer to "wallpaper": see [LockPicture]. */
        const val TYPE_WALLPAPER: Byte = 13

        /** Files shared to Bridge are waiting: "<count>\t<bytes>\t<first name>", see [SharedFiles]. */
        const val TYPE_SHARED: Byte = 12
        /** Part of a copied picture, both ways (see [PictureParts]). Only for a computer that said "pictures on". */
        const val TYPE_PICTURE: Byte = 14

        /** Conservative: the default ATT MTU is 23, of which 3 bytes are overhead. */
        private const val MIN_PAYLOAD = 20
        /**
         * An attribute value is at most 512 bytes whatever the MTU says. Macs
         * and PCs negotiate 517–527, and chunks cut to that size made the
         * stack throw "Notification should not be longer than max length of
         * an attribute value" on every message over 512 bytes: app icons never
         * arrived, and each failed chunk was silently dropped.
         */
        private const val MAX_PAYLOAD = 512
    }

    private var server: BluetoothGattServer? = null
    private var tx: BluetoothGattCharacteristic? = null
    private var txPlain: BluetoothGattCharacteristic? = null

    /**
     * One central that has subscribed: the Mac through the bonded door, a
     * PC through the plain one, or both at once. Everything that used to be
     * a single field lives here, per device, so two computers can be linked
     * at the same time without treading on each other's handshake, cipher,
     * or send queue.
     */
    private inner class Peer(val device: BluetoothDevice, val plain: Boolean) {
        val label = if (plain) "PC" else "Mac"
        /** The computer's own name and platform, from its "hello" (see [receive]). */
        @Volatile var name: String? = null
        var platform = if (plain) "windows" else "mac"
        val characteristic: BluetoothGattCharacteristic? get() = if (plain) txPlain else tx
        @Volatile var verified = false
        var pendingNonce: String? = null
        var crypto: Pairing.SessionCrypto? = null
        var mtuPayload = mtus[device] ?: MIN_PAYLOAD
        /** Reassembly buffers for messages coming in, by type: a command may arrive between the pieces of a picture. */
        val inboxes = HashMap<Byte, java.io.ByteArrayOutputStream>()
        /** Chunks waiting to go out; BLE only allows one notification in flight per link. */
        val outbox = ArrayDeque<ByteArray>()
        /** A picture's parts: whole messages that wait until nothing else has to go out. */
        val pictures = ArrayDeque<ByteArray>()
        /** Whether it wants pictures copied here, and the one it's sending. */
        @Volatile var wantsPictures = false
        val picture = PictureParts()
        val sending = AtomicBoolean(false)
        /** When `sending` was last set, so a lost onNotificationSent can't wedge the queue for good. */
        @Volatile var sendingSince = 0L
    }

    private val peers = java.util.concurrent.ConcurrentHashMap<BluetoothDevice, Peer>()
    /** MTU per link; negotiated before the subscription that creates the Peer. */
    private val mtus = java.util.concurrent.ConcurrentHashMap<BluetoothDevice, Int>()

    @Volatile var connected = false
        private set(value) { field = value; TunnelState.macLinked = value }
    @Volatile private var beating = false

    @SuppressLint("MissingPermission")
    private fun updateConnected() {
        val linked = peers.values.filter { it.verified }
        connected = linked.isNotEmpty()
        // Each linked computer by the name it gave us ("hello"), else its
        // Bluetooth name, else Mac/PC. The Bluetooth name is often just "Mac".
        TunnelState.linkedComputers = linked.map { p ->
            p.name ?: runCatching { p.device.name }.getOrNull()?.takeIf { it.isNotBlank() } ?: p.label
        }.sorted()
    }

    private val notificationListener: (String) -> Unit = { line ->
        send(TYPE_NOTIFICATION, line)
    }
    private val removalListener: (Int) -> Unit = { id -> send(TYPE_REMOVED, id.toString()) }
    private val mediaListener: (String) -> Unit = { line -> send(TYPE_MEDIA, line) }
    private val artListener: (String) -> Unit = { art -> send(TYPE_ART, art) }

    /**
     * Battery and network go out with the status. The battery broadcast fires
     * for every tenth of a degree too, so only a change of level or charging
     * counts as news.
     */
    private var lastBattery = -1 to false
    private val batteryWatcher = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            val now = batteryOf(intent)
            if (now != lastBattery) {
                lastBattery = now
                if (peers.isNotEmpty()) sendStatus()
                // "Last seen" on the phone's Computers card.
                peers.values.filter { it.verified }.forEach { p ->
                    p.name?.let { Prefs.rememberComputer(context, it, p.platform) }
                }
            }
        }
    }

    private fun batteryOf(intent: Intent?): Pair<Int, Boolean> {
        val level = intent?.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = intent?.getIntExtra(android.os.BatteryManager.EXTRA_SCALE, 100) ?: 100
        val plugged = (intent?.getIntExtra(android.os.BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0
        return (if (level >= 0 && scale > 0) level * 100 / scale else -1) to plugged
    }

    private fun network(): String {
        val cm = context.getSystemService(android.net.ConnectivityManager::class.java)
        val caps = cm?.getNetworkCapabilities(cm.activeNetwork) ?: return "none"
        return when {
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            else -> "other"
        }
    }

    // MARK: - Lifecycle

    /**
     * Toggling Bluetooth on the phone tears the GATT server down underneath
     * us (every later call throws DeadObjectException) and nothing brought it
     * back: the link was simply gone until the app restarted. So: watch the
     * adapter, drop everything when it goes off, rebuild when it's on again.
     */
    private var adapterWatcher: BroadcastReceiver? = null

    private fun watchAdapter() {
        if (adapterWatcher != null) return
        adapterWatcher = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                when (intent.getIntExtra(android.bluetooth.BluetoothAdapter.EXTRA_STATE, -1)) {
                    android.bluetooth.BluetoothAdapter.STATE_OFF -> {
                        main.removeCallbacksAndMessages(null)   // no restarts pending for a radio that's off
                        TunnelState.bluetoothOff = true
                        TunnelState.log("Bluetooth: turned off; link closed")
                        teardown()
                    }
                    android.bluetooth.BluetoothAdapter.STATE_ON -> {
                        TunnelState.bluetoothOff = false
                        TunnelState.log("Bluetooth: back on; restarting the link")
                        restartWhenReady(1)
                    }
                }
            }
        }
        context.registerReceiver(adapterWatcher, IntentFilter(android.bluetooth.BluetoothAdapter.ACTION_STATE_CHANGED))
        context.registerReceiver(bondWatcher, IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED))
    }

    /** A Mac pairing for the first time: pin its link as soon as bonding begins. */
    private val bondWatcher = object : BroadcastReceiver() {
        @SuppressLint("MissingPermission")
        override fun onReceive(ctx: Context, intent: Intent) {
            @Suppress("DEPRECATION")
            val device = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE) ?: return
            val state = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, -1)
            // Only a device linked to Bridge: other gadgets pairing with the
            // phone (earbuds) are none of our business, and pinning their
            // link got in the way of their own pairing.
            val ours = runCatching {
                ctx.getSystemService(BluetoothManager::class.java).getConnectedDevices(BluetoothProfile.GATT_SERVER).contains(device)
            }.getOrDefault(false)
            if (state == BluetoothDevice.BOND_BONDING && ours && !paramGatts.containsKey(device)) {
                TunnelState.log("Bluetooth: ${device.name ?: "a Mac"} is pairing; keeping the link stable")
                pinConnectionParameters(device)
            }
        }
    }

    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    /** Set by the stack's callbacks, so a restart can check it really came up. */
    @Volatile private var serviceReady = false
    @Volatile private var advertisingOk = false

    /**
     * Bluetooth back on. Right after STATE_ON the stack often isn't ready:
     * openGattServer() returns null, the service is never added, or the
     * advertiser isn't there yet, and start() used to log "advertising" anyway
     * and never try again. That was the "won't reconnect until I switch the
     * app off and on" bug. Now: wait a moment, start, check that both the
     * service and the advertisement actually came up, and retry if not.
     */
    private fun restartWhenReady(attempt: Int) {
        main.postDelayed({
            teardown()
            runCatching { start() }.onFailure { TunnelState.log("Bluetooth: restart failed: ${it.message}") }
            main.postDelayed({
                if (serviceReady && advertisingOk) {
                    TunnelState.log("Bluetooth: link ready again")
                } else if (TunnelState.bluetoothOff) {
                    // Switched off again meanwhile; STATE_ON will start over.
                } else if (attempt < 6) {
                    TunnelState.log("Bluetooth: not ready yet (service=$serviceReady advertising=$advertisingOk); retry $attempt")
                    restartWhenReady(attempt + 1)
                } else {
                    TunnelState.log("Bluetooth: couldn't restart the link; toggle Bridge off and on")
                }
            }, 3_000)
        }, if (attempt == 1) 1_500L else 2_000L * attempt)
    }

    /** Forgets the (dead) server so start() can make a new one. Keeps the adapter watcher. */
    private fun teardown() {
        beating = false
        heartbeatGeneration++
        serviceReady = false
        advertisingOk = false
        NotificationRelay.unsubscribe(notificationListener)
        NotificationRelay.unsubscribeRemovals(removalListener)
        MediaRelay.unsubscribe(mediaListener, artListener)
        runCatching { context.unregisterReceiver(batteryWatcher) }
        runCatching { stopAdvertising() }
        runCatching { server?.close() }
        server = null
        tx = null
        txPlain = null
        peers.clear()
        mtus.clear()
        connected = false
        TunnelState.linkedComputers = emptyList()
        paramGatts.values.forEach { runCatching { it.close() } }; paramGatts.clear()
    }

    fun start() {
        watchAdapter()
        if (server != null) return          // already advertising
        if (!hasPermissions()) {
            TunnelState.log("Bluetooth: permissions not granted yet")
            return
        }
        val manager = context.getSystemService(BluetoothManager::class.java)
        val adapter = manager?.adapter
        if (adapter == null || !adapter.isEnabled) {
            TunnelState.bluetoothOff = adapter != null
            TunnelState.log("Bluetooth: turned off")
            return
        }
        TunnelState.bluetoothOff = false

        val characteristicTx = BluetoothGattCharacteristic(
            TX,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ_ENCRYPTED,
        ).apply {
            addDescriptor(
                BluetoothGattDescriptor(
                    CCCD,
                    // Subscribing needs an encrypted (bonded) link, so a
                    // passer-by can't sign up for your notifications.
                    BluetoothGattDescriptor.PERMISSION_READ_ENCRYPTED or
                        BluetoothGattDescriptor.PERMISSION_WRITE_ENCRYPTED,
                )
            )
        }
        val characteristicRx = BluetoothGattCharacteristic(
            RX,
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE_ENCRYPTED,
        )
        val characteristicTxPlain = BluetoothGattCharacteristic(
            TX_PLAIN, BluetoothGattCharacteristic.PROPERTY_NOTIFY, BluetoothGattCharacteristic.PERMISSION_READ,
        ).apply {
            addDescriptor(BluetoothGattDescriptor(CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE))
        }
        val characteristicRxPlain = BluetoothGattCharacteristic(
            RX_PLAIN,
            BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        val service = BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY).apply {
            addCharacteristic(characteristicTx)
            addCharacteristic(characteristicRx)
            addCharacteristic(characteristicTxPlain)
            addCharacteristic(characteristicRxPlain)
        }

        server = openServer(manager)?.also { it.addService(service) }
        if (server == null) TunnelState.log("Bluetooth: couldn't open the GATT server yet")
        tx = characteristicTx
        txPlain = characteristicTxPlain
        advertise(adapter)
        NotificationRelay.subscribe(notificationListener)
        NotificationRelay.subscribeRemovals(removalListener)
        MediaRelay.subscribe(mediaListener, artListener)
        lastBattery = batteryOf(context.registerReceiver(batteryWatcher, IntentFilter(Intent.ACTION_BATTERY_CHANGED)))
        startHeartbeat()
        TunnelState.log("Bluetooth: advertising")
    }

    fun stop() {
        teardown()
        adapterWatcher?.let { runCatching { context.unregisterReceiver(it) } }
        adapterWatcher = null
        runCatching { context.unregisterReceiver(bondWatcher) }
    }

    /**
     * When this app's process is replaced (an update, a crash), the Bluetooth
     * link often survives at the controller level even though the GATT service
     * is gone, and the Mac has no way to tell. A ping every 30 s gives it one.
     */
    @Volatile private var heartbeatGeneration = 0

    private fun startHeartbeat() {
        if (beating) return
        beating = true
        val generation = heartbeatGeneration
        Thread({
            // A teardown and restart make a new thread; the old one, still
            // asleep, must not wake up and carry on beside it.
            while (beating && generation == heartbeatGeneration) {
                Thread.sleep(30_000)
                if (generation != heartbeatGeneration) break
                repinAll()
                if (peers.isNotEmpty()) sendStatus()
            }
        }, "ble-heartbeat").apply { isDaemon = true }.start()
    }

    /**
     * "keep on at=<millis>" from the Mac. Whichever side changed the setting
     * most recently wins, so neither device can silently overwrite the other:
     * if our copy is newer we keep it and answer with the truth instead.
     */
    private fun keepReady(message: String) {
        val words = message.trim().split(" ")
        val on = words.getOrNull(1) == "on"
        val theirs = words.firstOrNull { it.startsWith("at=") }
            ?.removePrefix("at=")?.toLongOrNull() ?: 0
        val ours = Prefs.keepReadyAt(context)
        if (theirs >= ours) {
            Prefs.setKeepReady(context, on, theirs)
            TunnelState.log("Mac set \"keep ready\" to $on (its change was newer)")
            if (on) TunnelService.current?.policy?.maybeStart("Mac asked to keep ready")
        } else {
            TunnelState.log("Ignored the Mac's \"keep ready\": this phone changed it more recently")
        }
        sendStatus()
    }

    /**
     * Tells the Mac what works right now. Doubles as the heartbeat, so the Mac's
     * picture of the phone is never more than 30 s stale.
     */
    fun sendStatus() {
        // A Mac on the Bluetooth link is very much still there, even though it
        // hasn't spoken over the tunnel. Without this the idle watchdog decides
        // it vanished and locks the phone down, which quietly kills the daemon
        // and drops the clipboard to Mac-to-phone only.
        if (peers.isNotEmpty()) TunnelState.macSeen()
        val daemon = DaemonManager.isDaemonAlive()
        val paused = TunnelService.current?.policy?.isPaused == true
        // The phone owns these settings; the Mac mirrors whatever it reports here.
        send(
            TYPE_STATUS,
            "daemon=${if (daemon) 1 else 0}" +
                " tunnel=${if (TunnelState.tunnelOn) 1 else 0}" +
                " ready=${if (TunnelState.tunnelOn && TunnelState.ready) 1 else 0}" +
                " keep=${if (Prefs.keepReady(context)) 1 else 0}" +
                " keepAt=${Prefs.keepReadyAt(context)}" +
                " paused=${if (paused) 1 else 0}" +
                // What the computers show in their phone status line.
                " battery=${lastBattery.first} charging=${if (lastBattery.second) 1 else 0}" +
                " net=${network()}" +
                // The mode chosen on the phone (Off can't be reported: Bluetooth
                // is off with it). Shown as an icon in the computers' top bar.
                " mode=${if (Prefs.tunnelEnabled(context)) "anywhere" else "nearby"}" +
                " model=${android.os.Build.MODEL.replace(' ', '_')}" +
                // The phone app's version and its updater's state ("avail:0.3.2",
                // "dl:0.3.2:45"…), so a computer can show and drive the update.
                " ver=${Updater.currentVersion(context)}" +
                // Android's API level: some things need 13 (33).
                " sdk=${android.os.Build.VERSION.SDK_INT}" +
                " upd=${Updater.statusCode()}" +
                // What's wrong, as short codes the computers word themselves
                // (see Health): "issues=keylost,battery", or empty.
                " issues=${Health.codes(context)}" +
                // When adbd will forget Bridge's key, so the computers can say "in 2 days".
                " keyexp=${KeyKeeper.expiresAt(context) ?: 0}" +
                // How a renewal is going, which is all a computer's Renew button can show.
                " keyrenew=${KeyKeeper.renewReport()}" +
                // "Share codes with computers": whether the Codes window may ask.
                " codes=${if (Prefs.shareCodes(context)) 1 else 0}" +
                // "Open apps while locked", for the computers' settings to show.
                " applock=${if (Prefs.appsWhileLocked(context)) 1 else 0}" +
                // Changes when the wallpaper does: a computer that has another
                // one asks for the picture (see [LockPicture]).
                " wall=${LockPicture.id(context)}" +
                // Takes copied pictures over Bluetooth.
                " pics=1"
        )
    }

    fun announceShared() = peers.values.filter { it.verified }.forEach { announceSharedTo(it) }

    private fun announceSharedTo(peer: Peer) {
        SharedFiles.announcement(peer.name)?.let { sendTo(peer, TYPE_SHARED, it) }
    }

    private fun sendIcon(pkg: String) {
        val png = runCatching {
            val drawable = context.packageManager.getApplicationIcon(pkg)
            val size = 96
            val bitmap = android.graphics.Bitmap.createBitmap(size, size, android.graphics.Bitmap.Config.ARGB_8888)
            val canvas = android.graphics.Canvas(bitmap)
            drawable.setBounds(0, 0, size, size)
            drawable.draw(canvas)
            val out = java.io.ByteArrayOutputStream()
            bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
            out.toByteArray()
        }.onFailure { TunnelState.log("Bluetooth: no icon for $pkg: ${it.message}") }.getOrNull() ?: return
        TunnelState.log("Bluetooth: sending the icon for $pkg (${png.size} bytes)")
        send(TYPE_ICON, pkg + "\t" + android.util.Base64.encodeToString(png, android.util.Base64.NO_WRAP))
    }

    // MARK: - Sending

    /** Queues one message for every verified computer (each gets its own cipher). */
    fun send(type: Byte, text: String) {
        for (peer in peers.values) if (peer.verified) sendTo(peer, type, text)
    }

    val wantsPictures: Boolean get() = peers.values.any { it.verified && it.wantsPictures }

    /** A copied picture for every computer that wants it, except the one it came from. */
    private fun sendPicture(mime: String, bytes: ByteArray, from: Peer? = null) {
        val parts = PictureParts.split(mime, bytes)
        for (peer in peers.values) {
            if (peer === from || !peer.verified || !peer.wantsPictures) continue
            synchronized(peer.pictures) { peer.pictures.clear(); peer.pictures.addAll(parts) }   // a newer copy replaces an older one
            TunnelState.log("Picture (${bytes.size / 1024} KB) on its way to the ${peer.label}")
            pump(peer)
        }
    }

    fun sendPicture(mime: String, bytes: ByteArray) = sendPicture(mime, bytes, null)

    /** Queues one message for one computer, split into MTU-sized chunks. */
    private fun sendTo(peer: Peer, type: Byte, text: String) {
        enqueue(peer, type, text)
        pump(peer)
    }

    private fun enqueue(peer: Peer, type: Byte, text: String) = enqueue(peer, type, text.toByteArray())

    private fun enqueue(peer: Peer, type: Byte, message: ByteArray) {
        if (!peer.verified && type != TYPE_AUTH) return      // strangers hear only the challenge
        // Through the plain door, everything after the handshake is ciphertext.
        val bytes = peer.crypto?.takeIf { peer.verified }?.seal(message) ?: message
        val room = peer.mtuPayload - 2      // type + "more" flag
        synchronized(peer.outbox) {
            if (bytes.isEmpty()) peer.outbox.add(byteArrayOf(type, 0))
            var offset = 0
            while (offset < bytes.size) {
                val size = minOf(room, bytes.size - offset)
                val more = if (offset + size < bytes.size) 1.toByte() else 0.toByte()
                peer.outbox.add(byteArrayOf(type, more) + bytes.copyOfRange(offset, offset + size))
                offset += size
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun pump(peer: Peer) {
        // The stack promises onNotificationSent for every notify, but if the
        // computer drops in between it never arrives. Without this guard
        // `sending` stayed true forever, and every later message (heartbeats
        // included) was queued and never sent: the Mac saw a link that never
        // spoke, dropped it after 90 s, reconnected, and looped like that all night.
        if (peer.sending.get() && System.currentTimeMillis() - peer.sendingSince > 3_000) {
            TunnelState.log("BLE: send acknowledgement never came from the ${peer.label}; resetting")
            peer.sending.set(false)
        }
        if (!peer.sending.compareAndSet(false, true)) return
        peer.sendingSince = System.currentTimeMillis()
        var chunk = synchronized(peer.outbox) { peer.outbox.poll() }
        if (chunk == null) synchronized(peer.pictures) { peer.pictures.poll() }?.let {
            enqueue(peer, TYPE_PICTURE, it)
            chunk = synchronized(peer.outbox) { peer.outbox.poll() }
        }
        val characteristic = peer.characteristic
        if (chunk == null || characteristic == null) { peer.sending.set(false); return }
        val ok = runCatching {
            if (Build.VERSION.SDK_INT >= 33) {
                server?.notifyCharacteristicChanged(peer.device, characteristic, false, chunk) ==
                    BluetoothGatt.GATT_SUCCESS
            } else {
                @Suppress("DEPRECATION")
                characteristic.value = chunk
                @Suppress("DEPRECATION")
                server?.notifyCharacteristicChanged(peer.device, characteristic, false) == true
            }
        }.onFailure { TunnelState.log("BLE notify threw: $it") }.getOrDefault(false)
        if (!ok) {
            // Couldn't hand it over; drop this chunk rather than wedge the queue.
            peer.sending.set(false)
            if (synchronized(peer.outbox) { peer.outbox.isNotEmpty() }) pump(peer)
        }
    }

    /**
     * Says it again if there's no answer. Linux may start listening a moment
     * after it has subscribed and miss the first one, and then both sides
     * waited until the computer gave up.
     */
    private fun challengeAgain(peer: Peer, nonce: String, time: Int) {
        main.postDelayed({
            if (peers[peer.device] !== peer || peer.verified || peer.pendingNonce != nonce) return@postDelayed
            TunnelState.log("Bluetooth: no answer from the ${peer.label} yet; challenging it again ($time)")
            sendTo(peer, TYPE_AUTH, "challenge $nonce")
            if (time < 5) challengeAgain(peer, nonce, time + 1)
        }, 3_000)
    }

    private fun packetSize(device: BluetoothDevice, mtu: Int) {
        val payload = (mtu - 3).coerceIn(MIN_PAYLOAD, MAX_PAYLOAD)
        mtus[device] = payload
        peers[device]?.mtuPayload = payload
    }

    // MARK: - Connection parameters

    /** One client handle per pinned (Mac) link, so two Macs, or a Mac plus a PC, each keep theirs. */
    private val paramGatts = java.util.concurrent.ConcurrentHashMap<BluetoothDevice, BluetoothGatt>()

    /**
     * Asks for sane parameters again on every pinned link. The stack
     * renegotiates parameters when *another* central connects (the Mac's
     * link went to the 720 ms timeout again the moment Windows linked and
     * dropped with "timed out" soon after), so this runs on each new
     * connection and with every heartbeat.
     *
     * BALANCED, not LOW_POWER, even though LOW_POWER would save more: its 20 s
     * supervision timeout is outside Apple's accessory limits (2–6 s), so
     * macOS rejects the update and the link stays on the 720 ms timeout.
     */
    /**
     * Re-pins now and again a little later. The stack tightens the existing
     * links *after* a new central connects (or drops), so pinning only at
     * that instant got overwritten a moment later and the Mac then timed out
     * within seconds; that was the run of 15-second drops whenever another
     * device was trying to connect.
     */
    @Volatile private var lastRepinBurst = 0L

    private fun repinSoon() {
        // At most one burst per 10 s. With two computers dropping and
        // reconnecting, a burst per event could pile up into a storm of
        // parameter updates while the links are at their most fragile.
        val now = System.currentTimeMillis()
        if (now - lastRepinBurst < 10_000) return
        lastRepinBurst = now
        repinAll()
        main.postDelayed({ repinAll() }, 1_500)
        main.postDelayed({ repinAll() }, 5_000)
    }

    @SuppressLint("MissingPermission")
    private fun repinAll() {
        paramGatts.values.forEach { runCatching { it.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_BALANCED) } }
    }

    /**
     * Android's GATT subrate manager renegotiates every new link to a 720 ms
     * supervision timeout (interval=24 latency=0 timeout=72, seen in logcat as
     * `gatt_subrate_mgr … mode:0`), and the Pixel radio then drops the link on
     * the first hiccup: the Mac sees "connection timed out" every few seconds.
     * A peripheral has no API for this, but a *client* handle on the same link
     * does: connectGatt() reuses the existing connection, and
     * requestConnectionPriority() puts sane parameters (5 s timeout) back.
     */
    @SuppressLint("MissingPermission")
    private fun pinConnectionParameters(device: BluetoothDevice) {
        paramGatts.remove(device)?.let { runCatching { it.close() } }
        paramGatts[device] = device.connectGatt(context, false, object : BluetoothGattCallback() {
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                if (newState == BluetoothProfile.STATE_CONNECTED) {
                    gatt.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_BALANCED)
                    // How much fits in one packet. The computer settles that once,
                    // when it connects; when this app restarts under a connection
                    // that stays up (every update), the new one never hears of it
                    // and sent everything 18 bytes at a time. Asking gets the answer.
                    gatt.requestMtu(517)
                }
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                if (status == BluetoothGatt.GATT_SUCCESS) packetSize(device, mtu)
            }
        }, BluetoothDevice.TRANSPORT_LE)
    }

    // MARK: - GATT server

    @SuppressLint("MissingPermission")
    private fun openServer(manager: BluetoothManager): BluetoothGattServer? =
        manager.openGattServer(context, object : BluetoothGattServerCallback() {

            override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
                // A Mac's link must be pinned *at connect*, as on main: a Mac
                // pairing for the first time sits in the "pair?" dialog for
                // seconds before it can subscribe, and with the 720 ms timeout
                // unpinned the link died in there and it never got in. A Mac
                // is the device that is (or is about to be) bonded; a fresh
                // one is caught by the bond watcher below the moment bonding
                // starts. Windows' plain door never bonds and is left alone.
                if (newState == BluetoothProfile.STATE_CONNECTED) {
                    if (device.bondState != BluetoothDevice.BOND_NONE) pinConnectionParameters(device)
                    repinSoon()     // a new link resets the others' parameters
                }
                if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    repinSoon()     // a link going away renegotiates the rest too
                    mtus.remove(device)
                    val peer = peers.remove(device) ?: return   // a stranger leaving; not our link
                    paramGatts.remove(device)?.let { runCatching { it.close() } }
                    updateConnected()
                    // The HCI reason says who ended it: 8 = supervision timeout
                    // (radio/parameters), 19 = the computer hung up, 22 = this
                    // phone did. Without it every drop looked the same.
                    val why = when (status) {
                        8 -> "link timed out"
                        19 -> "the ${peer.label} closed it"
                        22 -> "this phone closed it"
                        62 -> "couldn't establish the link"
                        else -> "status $status"
                    }
                    TunnelState.log("Bluetooth: the ${peer.label} disconnected ($why)" +
                        if (peers.isNotEmpty()) " (${peers.size} still linked)" else "")
                }
            }

            override fun onDescriptorWriteRequest(
                device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
                preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray,
            ) {
                // A computer subscribing (or unsubscribing) to notifications.
                if (descriptor.uuid == CCCD) {
                    val on = value.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                    val plain = descriptor.characteristic.uuid == TX_PLAIN
                    subscribe(device, requestId, responseNeeded, on, plain, 0)
                    return
                }
                if (responseNeeded) {
                    server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                }
            }

            /** A computer subscribing (or unsubscribing) to notifications. */
            @SuppressLint("MissingPermission")
            private fun subscribe(device: BluetoothDevice, requestId: Int, responseNeeded: Boolean,
                                  on: Boolean, plain: Boolean, waited: Long) {
                run {
                    // Pairing has just finished but Android hasn't said so yet:
                    // its bond state lags the radio by seconds (6 s on a Xiaomi),
                    // and a Mac subscribes the instant the link is encrypted. If
                    // we refused now, macOS would start pairing all over again
                    // (a second prompt, and often a failed one). So hold the
                    // answer a moment, until Android catches up.
                    if (on && !plain && device.bondState == BluetoothDevice.BOND_BONDING && waited < 12_000) {
                        main.postDelayed({ subscribe(device, requestId, responseNeeded, on, plain, waited + 250) }, 250)
                        return
                    }
                    // Through the bonded door the stack enforces encryption; the
                    // bond is checked here as well, because an encrypted-but-
                    // unbonded link is possible with some pairing modes. The
                    // plain door needs no bond: the handshake and AES-GCM do it.
                    if (on && !plain && device.bondState != BluetoothDevice.BOND_BONDED) {
                        // Refuse with "insufficient encryption", which is what Android
                        // itself answers on a Pixel: macOS then pairs the simple way
                        // (only the phone asks). "Insufficient authentication" asks
                        // for the stronger, man-in-the-middle-proof pairing instead:
                        // number comparison, which needs a confirmation on the Mac
                        // that macOS never shows, so pairing failed on phones whose
                        // stack lets this request through to us (Xiaomi, Android 12).
                        TunnelState.log("Bluetooth: an unpaired Mac tried to subscribe; asking it to pair")
                        if (responseNeeded) server?.sendResponse(device, requestId,
                            BluetoothGatt.GATT_INSUFFICIENT_ENCRYPTION, 0, null)
                        return
                    }
                    if (responseNeeded) {
                        server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                    }
                    if (!on) {
                        val gone = peers.remove(device)
                        updateConnected()
                        if (gone != null) TunnelState.log("Bluetooth: the ${gone.label} left")
                        return
                    }
                    // A fresh subscription starts a fresh handshake, even from a
                    // device we already knew. Other computers keep their links:
                    // the Mac and a PC can both be linked at once.
                    val peer = Peer(device, plain)
                    peers[device] = peer
                    updateConnected()
                    // Only now: doing this on the raw connect left the radio
                    // *initiating* an outgoing link while Windows dropped and
                    // re-dialled after bonding, and a controller can't accept
                    // a connection while it's initiating one.
                    // The Mac's link needs its parameters pinned (see
                    // pinConnectionParameters); Windows doesn't, and the
                    // client link it opens back to the PC is what made
                    // Windows offer to pair, which then broke the plain door.
                    if (!plain && !paramGatts.containsKey(device)) pinConnectionParameters(device)
                    TunnelState.log(if (plain) "Bluetooth: a PC subscribed (plain door); challenging it"
                                    else "Bluetooth: a paired Mac subscribed; challenging it")
                    val nonce = Pairing.nonce()
                    peer.pendingNonce = nonce
                    sendTo(peer, TYPE_AUTH, "challenge $nonce")
                    challengeAgain(peer, nonce, 1)
                }
            }

            override fun onCharacteristicWriteRequest(
                device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
                preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray,
            ) {
                if (characteristic.uuid == RX || characteristic.uuid == RX_PLAIN) {
                    peers[device]?.let { receive(it, value) }
                }
                if (responseNeeded) {
                    server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
                }
            }

            override fun onNotificationSent(device: BluetoothDevice, status: Int) {
                val peer = peers[device] ?: return
                peer.sending.set(false)
                pump(peer)      // next chunk, now that the stack is ready
            }

            override fun onServiceAdded(status: Int, service: BluetoothGattService) {
                serviceReady = status == BluetoothGatt.GATT_SUCCESS
                if (!serviceReady) TunnelState.log("Bluetooth: the stack refused the service (status $status)")
            }

            override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
                packetSize(device, mtu)
            }
        })

    /** Reassembles a message from one computer and acts on it. */
    private fun receive(peer: Peer, chunk: ByteArray) {
        if (chunk.size < 2) return
        val type = chunk[0]
        val more = chunk[1] == 1.toByte()
        val inbox = peer.inboxes.getOrPut(type) { java.io.ByteArrayOutputStream() }
        inbox.write(chunk, 2, chunk.size - 2)
        if (more) return
        val raw = inbox.toByteArray()
        inbox.reset()
        val plain = if (peer.verified && peer.crypto != null) {
            peer.crypto?.open(raw) ?: run { TunnelState.log("Bluetooth: dropped a message that didn't decrypt"); return }
        } else raw
        val message = if (type == TYPE_PICTURE) "" else String(plain)
        if (!peer.verified) {
            // Only the answer to our challenge gets through: "auth <hmac> <their nonce>".
            val words = message.trim().split(' ')
            val nonce = peer.pendingNonce
            if (type == TYPE_COMMAND && words.size == 3 && words[0] == "auth" && nonce != null &&
                Pairing.hmacMatches(Prefs.pairSecret(context), nonce, words[1])
            ) {
                peer.pendingNonce = null
                // Prove ourselves back *before* switching on the cipher: the
                // "ok" is the last plaintext message. On the plain door the
                // session key comes from the secret and both nonces.
                sendTo(peer, TYPE_AUTH, "ok " + Pairing.hmac(Prefs.pairSecret(context), words[2]))
                if (peer.plain) peer.crypto = Pairing.SessionCrypto(Prefs.pairSecret(context), nonce, words[2], phoneSide = true)
                peer.verified = true
                updateConnected()
                TunnelState.log(if (peer.plain) "Bluetooth: PC verified (encrypted session)" else "Bluetooth: Mac verified")
                TunnelState.macSeen()
                sendStatus()
                // A computer that just linked should see what's playing now.
                val (media, art) = MediaRelay.snapshot()
                art?.let { sendTo(peer, TYPE_ART, it) }
                sendTo(peer, TYPE_MEDIA, media)
            } else {
                TunnelState.log("Bluetooth: ignored a message from an unverified device")
            }
            return
        }
        if (type == TYPE_COMMAND) {
            // The Mac can switch the tunnel on from across the room, so the phone
            // can sit in the cheap Bluetooth-only mode until mirroring is wanted.
            when (message.trim()) {
                "tunnel on" -> {
                    TunnelState.log("Mac asked for the tunnel over Bluetooth")
                    TunnelService.setTunnel(context, true, remember = false)
                }
                // A computer closing what it opened for a session. Not when Anywhere
                // was chosen since: then the tunnel is there to stay.
                "tunnel off" -> if (Prefs.tunnelEnabled(context)) {
                    TunnelState.log("A computer is done with the tunnel; it stays on (Anywhere)")
                } else {
                    TunnelState.log("Mac turned the tunnel off over Bluetooth")
                    TunnelService.setTunnel(context, false, remember = false)
                }
                // The Anywhere switch in a computer's menu: the mode itself, as
                // if chosen on this screen, not just the tunnel for a session.
                "mode anywhere", "mode nearby" -> {
                    val anywhere = message.trim().endsWith("anywhere")
                    TunnelState.log("A computer switched the phone to ${if (anywhere) "Anywhere" else "Nearby"}")
                    Prefs.setTunnelEnabled(context, anywhere)
                    TunnelService.setTunnel(context, anywhere)
                }
                "pause" -> Thread({ TunnelService.current?.policy?.pause(15); sendStatus() }, "pause").start()
                "resume" -> Thread({ TunnelService.current?.policy?.resume(); sendStatus() }, "resume").start()
                "status" -> sendStatus()        // probes, and "what's your state?"
                "wallpaper" -> Thread({
                    LockPicture.message(context)?.let { sendTo(peer, TYPE_WALLPAPER, it) }
                }, "wallpaper").start()
                // The Codes window: Authenticator's codes, read by the helper (a few seconds).
                "codes" -> Thread({
                    sendTo(peer, TYPE_CODES, Codes.authenticator(context, "the ${peer.name ?: peer.label}"))
                }, "codes").start()
                // The refresh button: everything again, Now Playing and its cover included.
                "sync" -> {
                    sendStatus()
                    val (media, art) = MediaRelay.snapshot()
                    art?.let { sendTo(peer, TYPE_ART, it) }
                    sendTo(peer, TYPE_MEDIA, media)
                    TunnelState.log("Bluetooth: resynced the ${peer.label}")
                }
                "session over" -> {
                    // The Mac finished mirroring. Same as the tunnel's STOP, but
                    // over Bluetooth, which still works when the tunnel is the
                    // very thing that just died.
                    TunnelService.endSession(context, "A computer (over Bluetooth)")
                }
                // "keep on at=<millis>" carries a timestamp, so it can't match exactly.
                else -> when {
                    message.startsWith("keep ") -> keepReady(message)
                    // "pause 15": USB debugging off for that many minutes, the
                    // same as the tunnel's PAUSE and the phone's own tile.
                    // "icon com.whatsapp": the app's launcher icon as a small PNG,
                    // so the Mac/PC can show it on the notification. Sent once;
                    // the other side caches it.
                    message.startsWith("icon ") -> sendIcon(message.removePrefix("icon ").trim())
                    // "hello mac Bonevane's MacBook Pro": who this computer is,
                    // in its own words (the Bluetooth name is often just "Mac").
                    message.startsWith("hello ") -> {
                        val rest = message.removePrefix("hello ")
                        peer.platform = rest.substringBefore(' ').ifEmpty { peer.platform }
                        peer.name = rest.substringAfter(' ', "").trim().take(60).ifEmpty { null }
                        peer.name?.let { Prefs.rememberComputer(context, it, peer.platform) }
                        updateConnected()
                        announceSharedTo(peer)      // shared while no computer was near
                    }
                    // "reply 12 On my way": answer notification 12 through its
                    // own Reply action. The text is the rest of the line.
                    message.startsWith("reply ") -> {
                        val rest = message.removePrefix("reply ")
                        val id = rest.substringBefore(' ').toIntOrNull()
                        val text = rest.substringAfter(' ', "")
                        val key = id?.let { NotificationRelay.keyFor(it) }
                        val why = when {
                            key == null -> "unknown notification"
                            text.isBlank() -> "empty reply"
                            else -> NotificationService.current.let { svc ->
                                if (svc == null) "notification access is off" else svc.reply(key, text)
                            }
                        }
                        TunnelState.log(if (why == null) "Replied from the ${peer.label}" else "Couldn't reply from the ${peer.label}: $why")
                    }
                    // "dismiss 12": cleared on the computer, so clear it here.
                    message.startsWith("dismiss ") -> {
                        message.removePrefix("dismiss ").trim().toIntOrNull()
                            ?.let { NotificationRelay.keyFor(it) }
                            ?.let { NotificationService.current?.dismiss(it) }
                    }
                    // "media play|pause|toggle|next|prev|seek <ms>"
                    message.startsWith("media ") -> MediaRelay.command(message.removePrefix("media "))
                    message.startsWith("pause") -> {
                        val minutes = message.removePrefix("pause").trim().toIntOrNull() ?: 15
                        val policy = TunnelService.current?.policy
                        TunnelState.log("Mac/PC asked to pause: " +
                            (policy?.pause(minutes) ?: DaemonManager.stop(context, force = true)))
                        sendStatus()
                    }
                    // "macapps com.whatsapp org.telegram.messenger": the Android
                    // packages whose Mac twin is open, so their notifications
                    // would only be duplicates. Empty list = none open.
                    // "update check|install|pause|cancel": the phone app's update,
                    // driven from a computer. The phone downloads it itself.
                    message.startsWith("update ") -> {
                        when (message.removePrefix("update ").trim()) {
                            "check" -> Updater.check(context, manual = true)
                            "install" -> Updater.start(context)
                            "pause" -> Updater.pause(context)
                            "cancel" -> Updater.cancel(context)
                        }
                        TunnelState.log("The ${peer.label} asked for: $message")
                    }
                    // "renew key": use Bridge's ADB key now (it resets Android's expiry timer).
                    message.trim() == "renew key" -> {
                        if (!KeyKeeper.renew(context, reason = "asked by the ${peer.label}")) sendStatus()
                    }
                    // "pictures on": this computer takes pictures copied here.
                    message.startsWith("pictures") -> peer.wantsPictures = message.trim().endsWith(" on")
                    message.startsWith("macapps") ->
                        NotificationFilter.setOpenOnMac(message.removePrefix("macapps").trim().split(' ').filter { it.isNotEmpty() })
                    else -> TunnelState.log("Unknown Bluetooth command: $message")
                }
            }
            return
        }
        if (type == TYPE_PICTURE) {
            val (mime, bytes) = peer.picture.add(plain) ?: return
            Thread({
                val problem = ClipImage.put(context, mime, bytes)
                TunnelState.log(if (problem == null) "Picture from the ${peer.label} over Bluetooth" else "Picture from the ${peer.label}: $problem")
                if (problem == null && peers.values.any { it !== peer && it.verified && it.wantsPictures }) {
                    ClipImage.last(context)?.let { (m, b) -> PictureWatcher.smaller(m, b) }?.let { (m, b) -> sendPicture(m, b, from = peer) }
                }
            }, "picture").start()
            return
        }
        if (type == TYPE_CLIPBOARD) {
            // A normal app may write the clipboard in the background (reading it
            // is what Android forbids), so this direction needs no daemon.
            runCatching {
                // Remember it first: the watcher will see this very change come
                // back from the daemon, and must not send it to the Mac again.
                TunnelService.current?.clipboard?.lastValue = message
                context.getSystemService(android.content.ClipboardManager::class.java)
                    .setPrimaryClip(android.content.ClipData.newPlainText("Bridge", message))
                TunnelState.log("Clipboard from the ${peer.label} over Bluetooth")
            }
            // Pass it on to every other linked computer, so a copy on the Mac
            // reaches the PC too (and the other way round). Before, it stopped
            // at the phone: the watcher deliberately doesn't echo what a
            // computer sent, so the other computer never saw it.
            peers.values.filter { it !== peer && it.verified }.forEach { other ->
                sendTo(other, TYPE_CLIPBOARD, message)
                TunnelState.log("Clipboard passed on to the ${other.label}")
            }
        }
    }

    // MARK: - Advertising

    private var advertiseCallback: AdvertiseCallback? = null

    @SuppressLint("MissingPermission")
    private fun advertise(adapter: android.bluetooth.BluetoothAdapter) {
        val advertiser = adapter.bluetoothLeAdvertiser ?: run {
            TunnelState.log("Bluetooth: this phone can't advertise")
            return
        }
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(true)
            .setTimeout(0)          // keep advertising
            .build()
        // The name would push us past the 31-byte limit next to a 128-bit UUID,
        // so it goes in the scan response instead.
        // Plus a 4-byte tag from the pairing secret, so a computer paired with
        // another phone can tell this one isn't its own without connecting.
        // Without it, with two Bridge phones nearby, a Mac kept dialling
        // whichever it heard first, failed the handshake, and dialled it
        // again. Reveals nothing: it's a keyed hash, and the service UUID
        // already marks the phone as running Bridge.
        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(SERVICE))
            .addManufacturerData(0xFFFF, Pairing.advertTag(Prefs.pairSecret(context)))
            .build()
        val scanResponse = AdvertiseData.Builder().setIncludeDeviceName(true).build()
        val callback = object : AdvertiseCallback() {
            override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
                advertisingOk = true
            }

            override fun onStartFailure(errorCode: Int) {
                // 3 = already started: that's fine, it is advertising.
                advertisingOk = errorCode == ADVERTISE_FAILED_ALREADY_STARTED
                TunnelState.log("Bluetooth: advertising failed ($errorCode)")
            }
        }
        advertiseCallback = callback
        runCatching { advertiser.startAdvertising(settings, data, scanResponse, callback) }
            .onFailure { TunnelState.log("Bluetooth: ${it.message}") }
    }

    @SuppressLint("MissingPermission")
    private fun stopAdvertising() {
        val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter
        advertiseCallback?.let { adapter?.bluetoothLeAdvertiser?.stopAdvertising(it) }
        advertiseCallback = null
    }

    private fun hasPermissions(): Boolean {
        if (Build.VERSION.SDK_INT < 31) return true
        return listOf(
            "android.permission.BLUETOOTH_ADVERTISE",
            "android.permission.BLUETOOTH_CONNECT",
        ).all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    }
}

/** Whether this phone's Bluetooth is on. A phone without it has nothing to turn on: true. */
fun bluetoothIsOn(ctx: Context): Boolean =
    runCatching { ctx.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled }.getOrNull() != false

/**
 * Android's own "turn on Bluetooth?" question, since an app may not switch it
 * on by itself. It needs the Bluetooth permission; without that, the settings.
 */
fun turnOnBluetooth(ctx: Context) {
    fun open(action: String) = runCatching { ctx.startActivity(Intent(action).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    open(android.bluetooth.BluetoothAdapter.ACTION_REQUEST_ENABLE).onFailure { open(android.provider.Settings.ACTION_BLUETOOTH_SETTINGS) }
}
