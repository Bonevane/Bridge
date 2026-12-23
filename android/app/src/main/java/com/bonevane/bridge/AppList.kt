package com.bonevane.bridge

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import java.net.Socket

/**
 * The apps you can open in their own window on a computer:
 *
 *   APPS LIST                      "OK", then "<package>\t<name>" lines, then an empty line
 *   APPS ICONS\t<package>\t…       "OK", then "<package>\t<base64 PNG>" lines, then an empty line
 *
 * Only what the phone's own launcher shows.
 */
object AppList {
    fun serve(ctx: Context, client: Socket) {
        val input = client.getInputStream()
        val bytes = java.io.ByteArrayOutputStream()
        while (bytes.size() < 64 * 1024) { val c = input.read(); if (c < 0 || c == '\n'.code) break; bytes.write(c) }
        val f = bytes.toString("UTF-8").trim().split('\t')
        val out = client.getOutputStream().bufferedWriter()
        when (f[0]) {
            "LIST" -> {
                out.write("OK\n")
                for ((pkg, name) in apps(ctx)) out.write("$pkg\t$name\n")
            }
            "ICONS" -> {
                out.write("OK\n")
                val known = apps(ctx).map { it.first }.toSet()
                for (pkg in f.drop(1).filter { it in known }) {
                    val png = runCatching { icon(ctx, pkg) }.getOrNull() ?: continue
                    out.write(pkg + "\t" + android.util.Base64.encodeToString(png, android.util.Base64.NO_WRAP) + "\n")
                    out.flush()        // they appear one by one on a slow link
                }
            }
            else -> { out.write("ERR unknown command\n"); out.flush(); return }
        }
        out.write("\n"); out.flush()
    }

    private fun apps(ctx: Context): List<Pair<String, String>> {
        val pm = ctx.packageManager
        return pm.queryIntentActivities(Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0)
            .map { it.activityInfo.packageName to it.loadLabel(pm).toString().replace(Regex("\\p{Cntrl}"), " ").trim() }
            .filter { it.first != ctx.packageName }
            .distinctBy { it.first }
            .sortedBy { it.second.lowercase() }
    }

    private fun icon(ctx: Context, pkg: String): ByteArray {
        val drawable = ctx.packageManager.getApplicationIcon(pkg)
        val bitmap = Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888)
        drawable.setBounds(0, 0, 96, 96)
        drawable.draw(Canvas(bitmap))
        return java.io.ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }
}
