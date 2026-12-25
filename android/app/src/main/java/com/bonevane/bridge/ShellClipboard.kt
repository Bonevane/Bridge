package com.bonevane.bridge

import android.content.ClipData
import android.content.ClipDescription
import android.os.Binder
import android.os.IBinder
import android.os.Parcel
import java.lang.reflect.Proxy

/**
 * The clipboard as the helper (adb's shell user) may read it at any time.
 * There's no Context in a bare process, so this talks to the system service
 * itself. Its methods gained parameters over the years (a tag, a user, a
 * device), always strings first and then numbers, so they're filled in by type.
 */
class ShellClipboard {
    private val service: Any = run {
        val binder = Class.forName("android.os.ServiceManager").getMethod("getService", String::class.java)
            .invoke(null, "clipboard") as IBinder
        Class.forName("android.content.IClipboard\$Stub").getMethod("asInterface", IBinder::class.java).invoke(null, binder)!!
    }

    fun description() = call("getPrimaryClipDescription") as ClipDescription?
    fun clip() = call("getPrimaryClip") as ClipData?

    /**
     * Calls [copied] whenever something is copied, until the function it
     * returns is called. Null if this phone won't have it.
     */
    fun listen(copied: () -> Unit): (() -> Unit)? = runCatching {
        val type = Class.forName("android.content.IOnPrimaryClipChangedListener")
        // Android's end of it: any call that isn't about the object itself is "something was copied".
        val binder = object : Binder() {
            override fun onTransact(code: Int, data: Parcel, reply: Parcel?, flags: Int): Boolean {
                if (code != IBinder.FIRST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags)
                copied()
                return true
            }
        }
        val listener = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(type)) { self, method, args ->
            when (method.name) {
                "asBinder" -> binder
                "hashCode" -> System.identityHashCode(self)
                "equals" -> self === args?.firstOrNull()
                "toString" -> "Bridge's clipboard listener"
                else -> null
            }
        }
        call("addPrimaryClipChangedListener", listener)
        return@runCatching { runCatching { call("removePrimaryClipChangedListener", listener) }; Unit }
    }.getOrNull()

    private fun call(name: String, listener: Any? = null): Any? {
        val m = service.javaClass.methods.first { it.name == name }
        var strings = 0
        val args = m.parameterTypes.map { t ->
            if (listener != null && t.isInstance(listener)) return@map listener
            when (t) {
                String::class.java -> if (strings++ == 0) "com.android.shell" else null
                Int::class.javaPrimitiveType -> 0          // the main user, the phone itself
                else -> null
            }
        }
        return m.invoke(service, *args.toTypedArray())
    }
}
