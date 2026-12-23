package com.bonevane.bridge

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.os.Bundle
import android.os.IBinder
import android.os.ParcelFileDescriptor
import java.io.ByteArrayOutputStream

/**
 * The wallpaper as the helper (adb's shell user) may read it. Like
 * [ShellClipboard]: no Context in a bare process, so it asks the system
 * service itself, and fills in the parameters by type because they differ
 * between Android versions.
 */
object ShellWallpaper {
    /** The picture of [which] (1 home, 2 lock), cut to w × h around its middle, as a JPEG. */
    fun jpeg(which: Int, w: Int, h: Int): ByteArray {
        val raw = read(which) ?: (if (which != 1) read(1) else null) ?: error("no picture")
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(raw, 0, raw.size, bounds)
        var sample = 1
        while (bounds.outWidth / (sample * 2) >= w && bounds.outHeight / (sample * 2) >= h) sample *= 2
        val picture = BitmapFactory.decodeByteArray(raw, 0, raw.size, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: error("not a picture")
        val scale = maxOf(w.toFloat() / picture.width, h.toFloat() / picture.height)
        val cw = (w / scale).toInt().coerceIn(1, picture.width)
        val ch = (h / scale).toInt().coerceIn(1, picture.height)
        val left = (picture.width - cw) / 2
        val top = (picture.height - ch) / 2
        val out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        Canvas(out).drawBitmap(picture, Rect(left, top, left + cw, top + ch), Rect(0, 0, w, h), Paint(Paint.FILTER_BITMAP_FLAG))
        return ByteArrayOutputStream().also { out.compress(Bitmap.CompressFormat.JPEG, 82, it) }.toByteArray()
    }

    private fun read(which: Int): ByteArray? {
        val binder = Class.forName("android.os.ServiceManager").getMethod("getService", String::class.java)
            .invoke(null, "wallpaper") as IBinder
        val service = Class.forName("android.app.IWallpaperManager\$Stub").getMethod("asInterface", IBinder::class.java)
            .invoke(null, binder)!!
        // getWallpaperWithFeature since Android 11; its last parameters came later.
        val method = service.javaClass.methods.firstOrNull { it.name == "getWallpaperWithFeature" }
            ?: service.javaClass.methods.first { it.name == "getWallpaper" }
        var strings = 0
        var ints = 0
        val args = method.parameterTypes.map { t ->
            when (t) {
                String::class.java -> if (strings++ == 0) "com.android.shell" else null
                Int::class.javaPrimitiveType -> if (ints++ == 0) which else 0       // then the user: the phone's own
                Boolean::class.javaPrimitiveType -> true                            // as it's cropped on screen
                Bundle::class.java -> Bundle()
                else -> null
            }
        }
        val file = method.invoke(service, *args.toTypedArray()) as ParcelFileDescriptor? ?: return null
        return ParcelFileDescriptor.AutoCloseInputStream(file).use { it.readBytes() }.takeIf { it.isNotEmpty() }
    }
}
