package com.bonevane.bridge

import android.content.ClipData
import android.content.ClipDescription
import android.os.IBinder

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

    private fun call(name: String): Any? {
        val m = service.javaClass.methods.first { it.name == name }
        var strings = 0
        val args = m.parameterTypes.map { t ->
            when (t) {
                String::class.java -> if (strings++ == 0) "com.android.shell" else null
                Int::class.javaPrimitiveType -> 0          // the main user, the phone itself
                else -> null
            }
        }
        return m.invoke(service, *args.toTypedArray())
    }
}
