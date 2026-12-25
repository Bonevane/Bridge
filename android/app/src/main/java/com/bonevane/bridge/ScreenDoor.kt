package com.bonevane.bridge

import android.annotation.SuppressLint
import android.content.AttributionSource
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.Parcel
import android.view.Surface
import java.util.concurrent.ConcurrentHashMap

/**
 * How scrcpy gets the picture of an app's screen (see [AppScreen]) without a
 * mirror. A mirror sleeps with the phone's own screen, so with that completely
 * off the app's window stayed black, though the app was running fine.
 *
 * The screen belongs to one process and the video to another, and the only way
 * to hand over a picture between them is Android's Binder. Neither may offer
 * itself to the whole phone, so they meet at [TicketProvider], which talks to
 * the shell user only.
 */
class ScreenDoor(private val drawInto: (Surface?) -> Unit) : Binder() {
    private var viewer: IBinder? = null
    private val replaced = mutableSetOf<IBinder>()

    /** 1: draw into this surface from now on. 2: that viewer is done. (AppScreenDoor in scrcpy-server.patch) */
    override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
        if (code != FIRST_CALL_TRANSACTION && code != FIRST_CALL_TRANSACTION + 1) return super.onTransact(code, data, reply, flags)
        if (getCallingUid() != android.os.Process.myUid()) return false
        val who = data.readStrongBinder() ?: return false
        if (code == FIRST_CALL_TRANSACTION) {
            val surface = Surface.CREATOR.createFromParcel(data)
            synchronized(this) {
                // It was told already, and will notice in a moment.
                if (who in replaced) { surface.release(); return@synchronized }
                if (viewer != who) {
                    who.linkToDeath({ done(who) }, 0)
                    viewer?.let(::replace)
                    viewer = who
                }
                drawInto(surface)
            }
        } else done(who)
        reply?.writeNoException()
        return true
    }

    /**
     * Only one can have the picture, so the newest does: often it's the same
     * computer, back while its lost connection still looks alive from here.
     * The other goes on with a mirror.
     */
    private fun replace(old: IBinder) {
        replaced += old
        val nothing = Parcel.obtain()
        runCatching { old.transact(FIRST_CALL_TRANSACTION, nothing, null, FLAG_ONEWAY) }
        nothing.recycle()
    }

    /** A newer viewer may have come in the meantime; then the screen is theirs. */
    private fun done(who: IBinder) = synchronized(this) {
        replaced -= who
        if (viewer == who) { viewer = null; drawInto(null) }
    }

    companion object {
        /** In the app's process: the doors of the screens there are now. */
        private val doors = ConcurrentHashMap<String, IBinder>()

        fun put(id: String, door: IBinder) {
            runCatching { door.linkToDeath({ doors.remove(id, door) }, 0) }.onSuccess { doors[id] = door }
        }

        fun get(id: String): IBinder? = doors[id]

        /** In the shell's process, which has no ordinary way to reach a provider: as Android's own `content` does it. */
        @SuppressLint("PrivateApi", "DiscouragedPrivateApi", "BlockedPrivateApi")
        fun announce(id: Int, door: IBinder, shell: AttributionSource?) {
            val manager = Class.forName("android.app.ActivityManager").getMethod("getService").invoke(null)!!
            val token = Binder()
            val holder = manager.javaClass.getMethod("getContentProviderExternal", String::class.java, Int::class.javaPrimitiveType, IBinder::class.java, String::class.java)
                .invoke(manager, AUTHORITY, 0, token, null) ?: error("Bridge's app doesn't answer")
            try {
                val provider = holder.javaClass.getField("provider").get(holder)!!
                val extras = Bundle().apply { putBinder("door", door) }
                val text = String::class.java
                if (Build.VERSION.SDK_INT >= 31) {
                    provider.javaClass.getMethod("call", AttributionSource::class.java, text, text, text, Bundle::class.java)
                        .invoke(provider, shell, AUTHORITY, "screen-put", id.toString(), extras)
                } else {
                    provider.javaClass.getMethod("call", text, text, text, text, text, Bundle::class.java)
                        .invoke(provider, "com.android.shell", null, AUTHORITY, "screen-put", id.toString(), extras)
                }
            } finally {
                runCatching {
                    manager.javaClass.getMethod("removeContentProviderExternal", String::class.java, IBinder::class.java).invoke(manager, AUTHORITY, token)
                }
            }
        }

        private const val AUTHORITY = "com.bonevane.bridge.ticket"
    }
}
