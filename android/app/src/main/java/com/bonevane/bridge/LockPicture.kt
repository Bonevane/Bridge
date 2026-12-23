package com.bonevane.bridge

import android.app.WallpaperManager
import android.content.Context
import android.os.Build
import android.view.WindowManager

/**
 * The phone's lock screen wallpaper, for the small picture of this phone that
 * a computer shows. Apps can't read the wallpaper; the helper can (see
 * [ShellWallpaper]). It only goes to paired computers, over the encrypted
 * Bluetooth link, and only when it has changed.
 */
object LockPicture {
    private const val WIDTH = 360
    private var cached: Pair<String, String>? = null

    /** Changes whenever the wallpaper does. Needs no permission. */
    fun id(ctx: Context): String = runCatching {
        val wm = WallpaperManager.getInstance(ctx)
        val lock = wm.getWallpaperId(WallpaperManager.FLAG_LOCK)       // -1: the same as the home screen's
        if (lock >= 0) "l$lock" else "s${wm.getWallpaperId(WallpaperManager.FLAG_SYSTEM)}"
    }.getOrDefault("none")

    /**
     * "<id>\t<#rrggbb>\t<base64 JPEG>". The picture is empty for an animated
     * wallpaper; the computer then fills in the wallpaper's main colour.
     * Null while the helper isn't running: it's asked for again once it is.
     */
    @Synchronized fun message(ctx: Context): String? {
        val id = id(ctx)
        cached?.let { (known, text) -> if (known == id) return text }
        val wm = WallpaperManager.getInstance(ctx)
        val which = if (id.startsWith("l")) WallpaperManager.FLAG_LOCK else WallpaperManager.FLAG_SYSTEM
        val color = runCatching { wm.getWallpaperColors(which)?.primaryColor?.toArgb() }.getOrNull() ?: 0xFF2B3A55.toInt()
        val moving = runCatching {
            (if (Build.VERSION.SDK_INT >= 34) wm.getWallpaperInfo(which) else wm.wallpaperInfo) != null
        }.getOrDefault(false)
        var picture = ""
        if (!moving) {
            val (w, h) = screen(ctx)
            val reply = DaemonManager.call("WALLPAPER $which $WIDTH ${WIDTH * h / w}", timeoutMs = 15_000)?.firstOrNull() ?: return null
            if (reply.startsWith("OK ")) picture = reply.removePrefix("OK ")
            else TunnelState.log("Couldn't read the wallpaper: $reply")
        }
        val text = "$id\t#%06x\t%s".format(color and 0xFFFFFF, picture)
        cached = id to text
        return text
    }

    /** The screen as you hold it upright. */
    private fun screen(ctx: Context): Pair<Int, Int> {
        val size = if (Build.VERSION.SDK_INT >= 30) {
            val b = ctx.getSystemService(WindowManager::class.java).maximumWindowMetrics.bounds
            b.width() to b.height()
        } else 1080 to 2400
        return minOf(size.first, size.second).coerceAtLeast(1) to maxOf(size.first, size.second)
    }
}
