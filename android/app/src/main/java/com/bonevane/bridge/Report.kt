package com.bonevane.bridge

import android.content.Context
import android.os.Build
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

/**
 * "Report a problem": what you typed goes to Bridge's maker (reports/ in the
 * repository), with the versions and, if you leave that on, the end of the log.
 * Only when you tap Send.
 *
 * And, once per install, that there is one: "phone", Bridge's version and
 * Android's. No name, no id.
 */
object Report {
    private const val SERVER = "https://bridge-reports.fly.dev/report"
    private const val ADDRESSES = "https://raw.githubusercontent.com/Bonevane/Bridge/main/reports/address.txt"

    /** What goes along by itself; the form shows it. */
    fun facts(ctx: Context): String =
        "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}, Android ${Build.VERSION.RELEASE}, " +
            "Bridge ${Updater.currentVersion(ctx)}"

    enum class Outcome { SENT, KEPT, REFUSED }

    /** Blocking. What can't be sent now is kept, and [retry] sends it later. */
    fun send(ctx: Context, message: String, contact: String, withLog: Boolean): Outcome {
        val body = JSONObject()
            .put("message", message.take(5000))
            .put("contact", contact.take(200))
            .put("facts", "Phone: ${facts(ctx)}")
            .put("log", if (withLog) tidy(TunnelState.logText()).takeLast(20_000) else "")
            .toString()
        return deliver(ctx, body).also { if (it == Outcome.KEPT) keep(ctx, body) }
    }

    /** Counts the install and sends what was kept, at most once an hour. Called when Bridge opens and
     *  every minute by [ReadyPolicy]; returns at once. */
    @Synchronized fun retry(ctx: Context) {
        val now = System.currentTimeMillis()
        if (now - lastTry < 60 * 60_000L) return
        lastTry = now
        Thread {
            countInstall(ctx)
            for (file in kept(ctx)) {
                if (now - file.lastModified() > 30L * 86_400_000) { file.delete(); continue }
                val body = runCatching { file.readText() }.getOrNull() ?: continue
                if (deliver(ctx, body) == Outcome.KEPT) break       // still no way through
                file.delete()
                TunnelState.log("Sent a problem report that was waiting")
            }
        }.start()
    }

    @Volatile private var lastTry = 0L

    private fun countInstall(ctx: Context) {
        if (Prefs.installCounted(ctx) || Build.HARDWARE == "ranchu" || Build.HARDWARE == "goldfish") return      // or an emulator
        val body = JSONObject().put("app", "phone").put("bridge", Updater.currentVersion(ctx))
            .put("system", "Android ${Build.VERSION.RELEASE}").toString()
        if (deliver(ctx, body, "installed") != Outcome.KEPT) Prefs.setInstallCounted(ctx)
    }

    private fun folder(ctx: Context) = File(ctx.filesDir, "reports")
    private fun kept(ctx: Context): List<File> = folder(ctx).listFiles()?.sortedBy { it.name }.orEmpty()

    private fun keep(ctx: Context, body: String) {
        runCatching {
            folder(ctx).mkdirs()
            kept(ctx).dropLast(4).forEach { it.delete() }
            File(folder(ctx), "${System.currentTimeMillis()}.json").writeText(body)
        }
    }

    private fun deliver(ctx: Context, body: String, what: String = "report"): Outcome {
        for (address in addresses(ctx)) {
            val code = runCatching { post(address.removeSuffix("report") + what, body.toByteArray()) }
                .onFailure { if (what == "report") TunnelState.log("Report not sent: ${it.message}") }.getOrNull()
            if (code == 200) return Outcome.SENT
            if (code == 400 || code == 413) return Outcome.REFUSED   // it won't get better by waiting
        }
        return Outcome.KEPT
    }

    /** Where reports go now, from the repository, so it can move without an update. Then the one we know. */
    private fun addresses(ctx: Context): List<String> {
        val listed = runCatching {
            val conn = (URL(ADDRESSES).openConnection() as HttpURLConnection).apply { connectTimeout = 6_000; readTimeout = 6_000 }
            try { conn.inputStream.bufferedReader().use { it.readText() } } finally { conn.disconnect() }
        }.getOrNull()?.let(::readAddresses).orEmpty()
        return (listed + SERVER).distinct()
    }

    internal fun readAddresses(text: String): List<String> =
        text.lines().map { it.trim() }.filter { it.startsWith("https://") && ' ' !in it }.take(3)

    private fun post(address: String, body: ByteArray): Int {
        val conn = (URL(address).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            connectTimeout = 20_000          // it may have to wake up first
            readTimeout = 20_000
            doOutput = true
            setRequestProperty("Content-Type", "application/json")
            setFixedLengthStreamingMode(body.size)
        }
        try {
            conn.outputStream.use { it.write(body) }
            return conn.responseCode
        } finally {
            conn.disconnect()
        }
    }

    /** The log without what's nobody's business: keys, tickets and email addresses. */
    fun tidy(log: String): String = log
        .replace(Regex("endpoint[a-z0-9]{20,}"), "endpoint…")
        .replace(Regex("\\b[0-9a-fA-F]{32,}\\b"), "…")
        .replace(Regex("[\\w.+-]+@[\\w-]+\\.[\\w.]+"), "(email)")
}
