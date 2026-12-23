package com.bonevane.bridge

import android.app.Activity
import android.app.ActivityOptions
import android.os.Build
import android.os.Bundle

/**
 * Invisible; opens what a mirrored notification points to (the chat, the email)
 * and goes away. Started by the helper when you click the notification on a
 * computer. Only holders of WRITE_SECURE_SETTINGS (the shell, Bridge) may start it.
 */
class OpenNotificationActivity : Activity() {
    private var done = false

    // onResume rather than onCreate: with the phone locked this waits for the unlock.
    override fun onResume() {
        super.onResume()
        if (done) return
        done = true
        val key = NotificationRelay.keyFor(intent.getIntExtra("id", 0))
        val why = key?.let { NotificationService.current?.open(this, it) } ?: if (key == null) "it's no longer known" else null
        if (why != null) TunnelState.log("Couldn't open a notification: $why")
        finish()
        overridePendingTransition(0, 0)
    }

    companion object {
        fun options(): Bundle? = if (Build.VERSION.SDK_INT < 34) null else
            ActivityOptions.makeBasic().setPendingIntentBackgroundActivityStartMode(
                ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED).toBundle()
    }
}
