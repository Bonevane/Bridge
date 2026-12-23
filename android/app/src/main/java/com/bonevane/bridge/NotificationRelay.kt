package com.bonevane.bridge

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Mirrors the phone's notifications to the Mac.
 *
 * This is an ordinary Android API (a notification listener the user grants once
 * in Settings), not a privileged one, so it keeps working while USB debugging
 * is off: notifications arrive even when the phone is fully locked down.
 *
 * The text is handed to [NotificationRelay] as one line per notification, and
 * `ControlProxy` streams those lines to whoever asked for them.
 */
class NotificationService : NotificationListenerService() {

    companion object {
        /** The running listener, for replies, dismissals and media sessions. */
        @Volatile var current: NotificationService? = null
    }

    override fun onListenerConnected() {
        NotificationRelay.connected = true
        current = this
        TunnelState.log("Notification access granted")
        MediaRelay.start(this)
        Health.changed(this)
    }

    override fun onListenerDisconnected() {
        NotificationRelay.connected = false
        current = null
        MediaRelay.stop()
        Health.changed(this)
    }

    /** Gone on the phone (read, swiped, answered): gone on the computers too. */
    override fun onNotificationRemoved(sbn: StatusBarNotification) {
        NotificationRelay.removed(sbn.key)
    }

    /**
     * Replies through the notification's own Reply action, the same way a
     * watch or Android Auto does: fill its RemoteInput and fire its intent.
     * Returns why not, or null on success.
     */
    fun reply(key: String, text: String): String? {
        val sbn = runCatching { getActiveNotifications(arrayOf(key)) }.getOrNull()?.firstOrNull()
            ?: return "that notification is gone from the phone"
        val action = NotificationRelay.replyAction(sbn.notification) ?: return "it has no reply action"
        val inputs = action.remoteInputs ?: return "it has no reply field"
        val intent = android.content.Intent()
        val results = android.os.Bundle().apply { inputs.forEach { putCharSequence(it.resultKey, text) } }
        android.app.RemoteInput.addResultsToIntent(inputs, intent, results)
        return runCatching { action.actionIntent.send(this, 0, intent); null }
            .getOrElse { "the app refused it (${it.message})" }
    }

    /** Does what tapping it does; the app itself if it has no tap action. Null if that worked, else why not. */
    fun open(from: android.app.Activity, key: String): String? {
        val sbn = runCatching { getActiveNotifications(arrayOf(key)) }.getOrNull()?.firstOrNull()
        val tap = sbn?.notification?.contentIntent
        return runCatching {
            if (tap != null) tap.send(from, 0, null, null, null, null, OpenNotificationActivity.options())
            else {
                val pkg = key.split('|').getOrNull(1) ?: return "it's gone from the phone"   // "0|com.whatsapp|1|tag|10201"
                from.startActivity(packageManager.getLaunchIntentForPackage(pkg) ?: return "its app can't be opened")
            }
            null
        }.getOrElse { it.message ?: "refused" }
    }

    fun dismiss(key: String) {
        runCatching { cancelNotification(key) }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        if (sbn.packageName == packageName) return          // never mirror our own
        val n = sbn.notification ?: return

        val app = runCatching {
            packageManager.getApplicationLabel(
                packageManager.getApplicationInfo(sbn.packageName, 0)
            ).toString()
        }.getOrDefault(sbn.packageName)
        // Remembered even when skipped, so the user can find it in the list.
        Prefs.rememberApp(this, sbn.packageName, app)

        NotificationFilter.reasonToSkip(this, this, sbn)?.let { reason ->
            TunnelState.log("Not mirrored ($reason): $app")
            return
        }

        val extras = n.extras
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = fullText(extras)
        if (title.isBlank() && text.isBlank()) return
        val replyable = NotificationRelay.replyAction(n) != null
        val pkg = sbn.packageName

        if (!Prefs.shareCodes(this)) {
            NotificationRelay.post(app, title, text, pkg, sbn.key, replyable = replyable, clearable = sbn.isClearable)
            return
        }
        // Android 15+ hides code-bearing notifications from listeners like this
        // one ("Sensitive notification content hidden"). The helper, as the
        // shell user, may read the real text; ask it, off the main thread.
        if (Otp.isRedacted(text) || Otp.isRedacted(title)) {
            val key = sbn.key
            val clearable = sbn.isClearable
            Thread({
                val real = DaemonManager.notificationText(key)
                val (t, x) = real ?: (title to text)
                if (real == null) TunnelState.log("A code from $app is hidden by Android, and the helper isn't running to read it")
                NotificationRelay.post(app, t, x, pkg, key, replyable = replyable, clearable = clearable,
                    code = Otp.find(n, pkg, app, t, x))
            }, "otp-unredact").start()
            return
        }
        NotificationRelay.post(app, title, text, pkg, sbn.key, replyable = replyable, clearable = sbn.isClearable,
            code = Otp.find(n, pkg, app, title, text))
    }

    /**
     * The whole text, not just the collapsed first line. EXTRA_TEXT is what
     * the shade shows folded up; the "read more" part lives elsewhere
     * depending on the style the app used:
     *  - BigTextStyle (Gmail, banks, most apps): EXTRA_BIG_TEXT
     *  - MessagingStyle (chat apps): EXTRA_MESSAGES, newest last
     *  - InboxStyle (summaries of several items): EXTRA_TEXT_LINES
     * Whichever is longest wins, so a style that only repeats the short
     * line never hides a fuller one.
     */
    private fun fullText(extras: android.os.Bundle): String {
        val short = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        val big = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString().orEmpty()
        @Suppress("DEPRECATION")
        val message = extras.getParcelableArray(Notification.EXTRA_MESSAGES)
            ?.lastOrNull()?.let { (it as? android.os.Bundle)?.getCharSequence("text")?.toString() }
            .orEmpty()
        val lines = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
            ?.joinToString(" · ") { it.toString().trim() }.orEmpty()
        return listOf(short, big, message, lines).maxBy { it.trim().length }.trim()
    }
}

/** Shared fan-out point between the listener service and the tunnel. */
object NotificationRelay {
    @Volatile var connected = false

    private val subscribers = CopyOnWriteArrayList<(String) -> Unit>()
    private val removalSubscribers = CopyOnWriteArrayList<(Int) -> Unit>()

    /**
     * Short ids for notification keys (which run to 60+ characters, a lot for
     * Bluetooth), so a computer can say "reply 12 …" or "dismiss 12". The
     * same key keeps its id, which is also what lets a computer replace an
     * updated notification (a chat's next message) instead of stacking it.
     */
    private val idsByKey = object : LinkedHashMap<String, Int>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Int>) = size > 300
    }
    private val keysById = HashMap<Int, String>()
    /**
     * Starts at the clock, not at 1: this is only in memory, and a computer may
     * still show notifications from before Bridge last restarted. With numbers
     * used again, a reply or a click on an old one could reach a different chat.
     * (Seconds since 2025: fits an Int, and no phone gets one a second for long.)
     */
    private var nextId = (System.currentTimeMillis() / 1000 - 1_735_689_600L).toInt().coerceAtLeast(1)

    @Synchronized private fun idFor(key: String): Int =
        idsByKey.getOrPut(key) { nextId++.also { keysById[it] = key } }.also {
            if (keysById.size > 400) keysById.keys.retainAll(idsByKey.values.toSet())
        }

    @Synchronized fun keyFor(id: Int): String? = keysById[id]

    /** The action a watch would use to reply: the first one with a text field. */
    fun replyAction(n: Notification?): Notification.Action? =
        n?.actions?.firstOrNull { a -> a.remoteInputs?.any { it.allowFreeFormInput } == true }

    /**
     * One notification as a single line, tab separated: app, title, text,
     * package (for its icon), id (for reply/dismiss), flags ("r" = can be
     * replied to, "c" = can be cleared), and when it carries a sign-in code
     * (only with "Share codes" on), the code and who it's from.
     */
    fun post(app: String, title: String, text: String, pkg: String = "", key: String? = null,
             replyable: Boolean = false, clearable: Boolean = true, code: Otp.Found? = null) {
        fun clean(s: String) = s.replace('\t', ' ').replace('\n', ' ').trim()
        val id = key?.let { idFor(it) } ?: 0
        val flags = (if (replyable) "r" else "") + (if (clearable) "c" else "")
        var line = "${clean(app)}\t${clean(title)}\t${clean(text)}\t${clean(pkg)}\t$id\t$flags"
        if (code != null) line += "\t${code.code}\t${clean(code.from)}"
        subscribers.forEach { runCatching { it(line) } }
    }

    /** A mirrored notification left the phone: tell the computers its id. */
    fun removed(key: String) {
        val id = synchronized(this) { idsByKey[key] } ?: return
        removalSubscribers.forEach { runCatching { it(id) } }
    }

    fun subscribeRemovals(listener: (Int) -> Unit) { removalSubscribers.add(listener) }
    fun unsubscribeRemovals(listener: (Int) -> Unit) { removalSubscribers.remove(listener) }

    fun subscribe(listener: (String) -> Unit) { subscribers.add(listener) }
    fun unsubscribe(listener: (String) -> Unit) { subscribers.remove(listener) }

    /** Whether the user has granted notification access to Bridge. */
    fun hasAccess(ctx: Context): Boolean {
        val enabled = Settings.Secure.getString(ctx.contentResolver, "enabled_notification_listeners").orEmpty()
        val me = ComponentName(ctx, NotificationService::class.java).flattenToString()
        return enabled.split(':').any { it == me || it.endsWith(NotificationService::class.java.name) }
    }
}
