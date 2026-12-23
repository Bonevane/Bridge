package com.bonevane.bridge

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import java.nio.ByteBuffer

/**
 * Photos often keep their rotation as a note beside the pixels. BitmapFactory
 * ignores it, and saving the picture again drops it, so a portrait photo would
 * come out sideways. ImageDecoder turns the pixels itself, in every format.
 */
object Upright {
    /** The picture, at most [side] px, or null when this phone can't read it. */
    fun decode(file: ByteArray, side: Int): Bitmap? = runCatching {
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(file))) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE      // one we can read back
            val scale = side.toFloat() / maxOf(info.size.width, info.size.height)
            if (scale < 1) decoder.setTargetSize((info.size.width * scale).toInt().coerceAtLeast(1), (info.size.height * scale).toInt().coerceAtLeast(1))
        }
    }.getOrNull()
}
