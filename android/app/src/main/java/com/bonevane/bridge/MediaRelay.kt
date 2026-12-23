package com.bonevane.bridge

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.VolumeProvider
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.util.concurrent.CopyOnWriteArrayList

/**
 * What the phone is playing, for the computers' Now Playing card, and the
 * controls back. Any app with a media session (Spotify, YouTube, podcasts…).
 *
 * Reading other apps' media sessions needs no extra permission for a
 * notification listener: Bridge already is one. So this works with USB
 * debugging off, like notifications.
 *
 * Sent as one tab-separated line of key=value pairs (titles have spaces):
 *   state=playing  app=Spotify  pkg=…  title=…  artist=…  album=…
 *   vol=<step>  volmax=<steps> (left out when it can't be changed)
 *   pos=<ms>  dur=<ms>  at=<epoch ms when pos was true>  art=<key>
 * "state=none" when nothing is playing. The receiver moves the position
 * along by itself between updates, so nothing is sent while a song plays.
 * Album art goes separately, once per track, as "<key>\t<base64 JPEG>".
 */
object MediaRelay {
    private val main = Handler(Looper.getMainLooper())
    private val listeners = CopyOnWriteArrayList<(String) -> Unit>()
    private val artListeners = CopyOnWriteArrayList<(String) -> Unit>()

    private var manager: MediaSessionManager? = null
    private var component: ComponentName? = null
    private var controller: MediaController? = null
    @Volatile private var lastLine = "state=none"
    @Volatile private var lastArt: String? = null   // "key\tbase64"
    private var lastArtKey: String? = null
    private var lastArtLook = 0

    fun subscribe(line: (String) -> Unit, art: (String) -> Unit) {
        listeners.add(line); artListeners.add(art)
    }

    fun unsubscribe(line: (String) -> Unit, art: (String) -> Unit) {
        listeners.remove(line); artListeners.remove(art)
    }

    /** The current state, for a computer that has just linked. */
    fun snapshot(): Pair<String, String?> = lastLine to lastArt

    private val sessionsChanged = MediaSessionManager.OnActiveSessionsChangedListener { sessions ->
        pick(sessions.orEmpty())
    }

    private val callback = object : MediaController.Callback() {
        override fun onPlaybackStateChanged(state: PlaybackState?) = publish()
        override fun onMetadataChanged(metadata: MediaMetadata?) = publish()
        /** The volume of a speaker it's casting to. The phone's own comes with [volumeChanged]. */
        override fun onAudioInfoChanged(info: MediaController.PlaybackInfo) = publish()
        override fun onSessionDestroyed() {
            controller = null
            manager?.let { m -> component?.let { pick(runCatching { m.getActiveSessions(it) }.getOrDefault(emptyList())) } }
        }
    }

    /** The volume keys, or another app. Not in the SDK by name, but sent by every Android. */
    private val volumeChanged = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.getIntExtra("android.media.EXTRA_VOLUME_STREAM_TYPE", -1) == AudioManager.STREAM_MUSIC) publish()
        }
    }
    private var audio: AudioManager? = null

    /** Whether the music comes out of something else, such as a cast speaker, with a volume of its own. */
    private fun remote(c: MediaController) = c.playbackInfo?.playbackType == MediaController.PlaybackInfo.PLAYBACK_TYPE_REMOTE

    /** The volume that turning the slider would change, as step to steps; null if it can't. */
    private fun volume(c: MediaController): Pair<Int, Int>? {
        val (now, max) = if (remote(c)) {
            val info = c.playbackInfo ?: return null
            if (info.volumeControl != VolumeProvider.VOLUME_CONTROL_ABSOLUTE) return null
            info.currentVolume to info.maxVolume
        } else {
            val a = audio ?: return null
            if (a.isVolumeFixed) return null
            a.getStreamVolume(AudioManager.STREAM_MUSIC) to a.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        }
        return if (max > 0) now.coerceIn(0, max) to max else null
    }

    private fun setVolume(c: MediaController, step: Int) {
        val max = volume(c)?.second ?: return
        // 0: without the volume slider popping up on the phone.
        if (remote(c)) c.setVolumeTo(step.coerceIn(0, max), 0)
        else runCatching { audio?.setStreamVolume(AudioManager.STREAM_MUSIC, step.coerceIn(0, max), 0) }
            .onFailure { TunnelState.log("Volume: ${it.message}") }
    }

    fun start(ctx: Context) {
        main.post {
            if (audio == null) {
                audio = ctx.getSystemService(AudioManager::class.java)
                val filter = IntentFilter("android.media.VOLUME_CHANGED_ACTION")
                val app = ctx.applicationContext
                if (Build.VERSION.SDK_INT >= 33) app.registerReceiver(volumeChanged, filter, Context.RECEIVER_NOT_EXPORTED)
                else app.registerReceiver(volumeChanged, filter)
            }
            val m = ctx.getSystemService(MediaSessionManager::class.java) ?: return@post
            val c = ComponentName(ctx, NotificationService::class.java)
            manager = m; component = c
            runCatching {
                m.addOnActiveSessionsChangedListener(sessionsChanged, c, main)
                pick(m.getActiveSessions(c))
            }.onFailure { TunnelState.log("Now Playing unavailable: ${it.message}") }
        }
    }

    fun stop() {
        main.post {
            runCatching { manager?.removeOnActiveSessionsChangedListener(sessionsChanged) }
            controller?.unregisterCallback(callback)
            controller = null
            manager = null
            if (audio != null) runCatching { AppContext.value.unregisterReceiver(volumeChanged) }
            audio = null
        }
    }

    /** The session to show: one that's playing, else the most recent one. */
    private fun pick(sessions: List<MediaController>) {
        val best = sessions.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PLAYING }
            ?: sessions.firstOrNull()
        if (best?.sessionToken != controller?.sessionToken) {
            controller?.unregisterCallback(callback)
            controller = best
            best?.registerCallback(callback, main)
        }
        publish()
    }

    private fun publish() {
        val c = controller
        val meta = c?.metadata
        val state = c?.playbackState
        val line = if (c == null || meta == null || state == null || state.state == PlaybackState.STATE_NONE ||
            state.state == PlaybackState.STATE_STOPPED) {
            "state=none"
        } else {
            fun clean(s: CharSequence?) = s?.toString()?.replace('\t', ' ')?.replace('\n', ' ')?.trim().orEmpty()
            val title = clean(meta.getText(MediaMetadata.METADATA_KEY_TITLE))
            val artist = clean(meta.getText(MediaMetadata.METADATA_KEY_ARTIST)
                ?: meta.getText(MediaMetadata.METADATA_KEY_ALBUM_ARTIST))
            val album = clean(meta.getText(MediaMetadata.METADATA_KEY_ALBUM))
            val app = runCatching {
                val pm = AppContext.value.packageManager
                pm.getApplicationLabel(pm.getApplicationInfo(c.packageName, 0)).toString()
            }.getOrDefault(c.packageName)
            val playing = state.state == PlaybackState.STATE_PLAYING || state.state == PlaybackState.STATE_BUFFERING
            val artKey = sendArtIfNew(meta, title, artist, album)
            // Position as of a known moment; the computer runs the clock itself.
            val elapsedNow = android.os.SystemClock.elapsedRealtime()
            val pos = if (playing && state.lastPositionUpdateTime > 0)
                state.position + ((elapsedNow - state.lastPositionUpdateTime) * state.playbackSpeed).toLong()
            else state.position
            val volume = volume(c)
            listOfNotNull(
                "state=${if (playing) "playing" else "paused"}",
                "app=${clean(app)}", "pkg=${c.packageName}",
                "title=$title", "artist=$artist", "album=$album",
                // Before pos: what comes after it doesn't count as news below.
                volume?.let { "vol=${it.first}\tvolmax=${it.second}" },
                "pos=${pos.coerceAtLeast(0)}",
                "dur=${meta.getLong(MediaMetadata.METADATA_KEY_DURATION).coerceAtLeast(0)}",
                "at=${System.currentTimeMillis()}",
                "art=${artKey.orEmpty()}",
            ).joinToString("\t")
        }
        // Position alone moving on is not news: the computer extrapolates.
        if (line.substringBefore("\tpos=") == lastLine.substringBefore("\tpos=") &&
            line.contains("state=playing") == lastLine.contains("state=playing") &&
            kotlin.math.abs(posOf(line) - expectedPos(lastLine)) < 2_000) {
            // Nothing new to say about the track, but its cover may just have
            // arrived (players often add it a moment after the title). Send
            // the cover on its own; the computers attach it to the song on
            // screen. Without this it waited for the next button press.
            pendingArt?.let { art -> pendingArt = null; artListeners.forEach { runCatching { it(art) } } }
            return
        }
        lastLine = line
        listeners.forEach { runCatching { it(line) } }
        // The cover goes *after* the line: it's ~20 Bluetooth packets, and
        // queued first it held the new title and state back until it had all
        // crawled across, which is why a skip felt slow to show.
        pendingArt?.let { art -> pendingArt = null; artListeners.forEach { runCatching { it(art) } } }
    }

    private fun field(line: String, key: String) =
        line.split('\t').firstOrNull { it.startsWith("$key=") }?.substringAfter('=')

    private fun posOf(line: String) = field(line, "pos")?.toLongOrNull() ?: 0

    /** Where the last sent position should be by now, if it was playing. */
    private fun expectedPos(line: String): Long {
        val pos = posOf(line)
        if (!line.contains("state=playing")) return pos
        val at = field(line, "at")?.toLongOrNull() ?: return pos
        return pos + (System.currentTimeMillis() - at)
    }

    /** A new cover, ready to go out once the line describing its track has. */
    private var pendingArt: String? = null

    /**
     * Album art, small (96 px JPEG at 70%, about 3 KB: it's shown at 48–56
     * px, and every KB is several Bluetooth packets), once per track and
     * picture. Spotify puts a placeholder with a new title and the real cover a
     * moment later, so a song whose picture changes sends it again, under the
     * same key, which makes the computers replace the one they have.
     * Returns its key; the image itself is sent after the line (see publish).
     */
    private fun sendArtIfNew(meta: MediaMetadata, title: String, artist: String, album: String): String? {
        val bitmap = meta.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            ?: meta.getBitmap(MediaMetadata.METADATA_KEY_ART)
            ?: meta.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON)
            ?: return null
        val key = Integer.toHexString("$title|$artist|$album".hashCode())
        val look = look(bitmap)
        if (key == lastArtKey && look == lastArtLook) return key
        val jpeg = runCatching {
            val scaled = Bitmap.createScaledBitmap(bitmap, 96, 96 * bitmap.height / bitmap.width.coerceAtLeast(1), true)
            java.io.ByteArrayOutputStream().also { scaled.compress(Bitmap.CompressFormat.JPEG, 70, it) }.toByteArray()
        }.getOrNull() ?: return null
        if (key == lastArtKey) TunnelState.log("Now Playing: the song's real cover arrived")
        lastArtKey = key
        lastArtLook = look
        val message = key + "\t" + android.util.Base64.encodeToString(jpeg, android.util.Base64.NO_WRAP)
        lastArt = message
        pendingArt = message
        return key
    }

    /** Tells two pictures apart, cheaply: a tiny copy's pixels as one number. */
    private fun look(bitmap: Bitmap): Int = runCatching {
        val soft = if (bitmap.config == Bitmap.Config.HARDWARE) bitmap.copy(Bitmap.Config.ARGB_8888, false) else bitmap
        val tiny = Bitmap.createScaledBitmap(soft, 16, 16, true)
        IntArray(256).also { tiny.getPixels(it, 0, 16, 0, 0, 16, 16) }.contentHashCode()
    }.getOrDefault(0)

    /** "media play|pause|toggle|next|prev|seek <ms>|volume <step>" from a computer. */
    fun command(args: String) {
        main.post {
            val c = controller
            val t = c?.transportControls ?: run {
                TunnelState.log("Media: ${args.trim()} ignored, no player")
                return@post
            }
            val words = args.trim().split(' ')
            if (words.first() == "volume") {        // many a second while it's dragged: not logged
                words.getOrNull(1)?.toIntOrNull()?.let { setVolume(c, it) }
                return@post
            }
            when (words.firstOrNull()) {
                "play" -> t.play()
                "pause" -> t.pause()
                "toggle" -> if (c.playbackState?.state == PlaybackState.STATE_PLAYING) t.pause() else t.play()
                "next" -> t.skipToNext()
                "prev" -> t.skipToPrevious()
                "seek" -> words.getOrNull(1)?.toLongOrNull()?.let { t.seekTo(it) }
            }
            TunnelState.log("Media: ${words.firstOrNull()} sent to ${c.packageName} " +
                "(its state ${c.playbackState?.state}, ${if (remote(c)) "playing on another device" else "playing on this phone"})")
        }
    }
}
