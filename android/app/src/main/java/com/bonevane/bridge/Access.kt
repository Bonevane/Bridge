package com.bonevane.bridge

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings

/**
 * Everything Bridge needs the user to grant, in one place, with the screen that
 * grants it. Android scatters these across half a dozen settings pages, so the
 * app lists them with their current state and a button that goes straight there.
 */
data class Access(
    /** Stable key, for remembering that its settings screen was opened. */
    val id: String,
    val name: String,
    /** What it's for, in a few words. */
    val why: String,
    /** What happens without it, in a few words. */
    val without: String,
    val granted: Boolean,
    /** The screen that grants it. */
    val intent: Intent?,
    /** True when a runtime permission prompt is the right way to ask. */
    val runtimePermissions: List<String> = emptyList(),
    /** Where to go instead if [intent]'s screen doesn't exist on this phone. */
    val fallback: Intent? = null,
) {
    companion object {

        /** Everything you can allow by hand. The rest comes from Set Up Over USB. */
        fun all(ctx: Context): List<Access> = listOfNotNull(
            notifications(ctx),
            notificationAccess(ctx),
            bluetooth(ctx),
            battery(ctx),
            xiaomiAutostart(ctx),
        )

        private fun notifications(ctx: Context) = Access(
            id = "status",
            name = "Notifications",
            why = "Shows when Bridge is running",
            without = "You won't see when Bridge is running",
            granted = Build.VERSION.SDK_INT < 33 ||
                ctx.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED,
            intent = appNotificationSettings(ctx),
            runtimePermissions = if (Build.VERSION.SDK_INT >= 33)
                listOf(android.Manifest.permission.POST_NOTIFICATIONS) else emptyList(),
        )

        private fun notificationAccess(ctx: Context) = Access(
            id = "notifications",
            name = "Notification access",
            why = "Sends them to your computer",
            without = "Computers can't show your notifications",
            granted = NotificationRelay.hasAccess(ctx),
            intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS),
        )

        private fun bluetooth(ctx: Context) = Access(
            id = "nearby",
            name = "Nearby devices",
            why = "Links over Bluetooth",
            without = "Nothing will sync over Bluetooth",
            granted = Build.VERSION.SDK_INT < 31 || listOf(
                "android.permission.BLUETOOTH_ADVERTISE",
                "android.permission.BLUETOOTH_CONNECT",
            ).all { ctx.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED },
            intent = appDetails(ctx),
            runtimePermissions = if (Build.VERSION.SDK_INT >= 31) listOf(
                "android.permission.BLUETOOTH_ADVERTISE",
                "android.permission.BLUETOOTH_CONNECT",
            ) else emptyList(),
        )

        private fun battery(ctx: Context) = Access(
            id = "battery",
            name = "Unrestricted battery",
            why = "Keeps the link alive",
            without = "Links may drop",
            granted = ctx.getSystemService(PowerManager::class.java)
                .isIgnoringBatteryOptimizations(ctx.packageName),
            intent = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:${ctx.packageName}"),
            ),
        )

        /**
         * Android 13+ greys out Notification access for apps installed outside
         * a store until "Allow restricted settings" is tapped in App info.
         */
        fun mayBeRestricted(ctx: Context): Boolean {
            if (Build.VERSION.SDK_INT < 33) return false
            val from = runCatching { ctx.packageManager.getInstallSourceInfo(ctx.packageName).installingPackageName }.getOrNull()
            return from != "com.android.vending"
        }

        /** Xiaomi, Redmi and POCO all run MIUI/HyperOS and report Xiaomi here. */
        fun isXiaomi(): Boolean =
            listOf(Build.MANUFACTURER, Build.BRAND).any { it.equals("xiaomi", true) || it.equals("redmi", true) || it.equals("poco", true) }

        /**
         * MIUI's own switch, on top of Android's: with Autostart off it refuses
         * to start an app's background parts, including the notification
         * listener Android itself has to launch. Notification access then looks
         * granted and nothing arrives ("AutoStartManagerService: Reject service").
         */
        private fun xiaomiAutostart(ctx: Context): Access? {
            if (!isXiaomi()) return null
            return Access(
                id = "autostart",
                name = "Autostart",
                why = "Lets Bridge run in the background",
                without = "Xiaomi stops Bridge in the background",
                granted = miuiAutostartAllowed(ctx),
                intent = autostartIntent(),
                fallback = appDetails(ctx),
            )
        }

        /** MIUI's Autostart screen (callers fall back to App info if it's missing). */
        fun autostartIntent(): Intent = Intent().setClassName("com.miui.securitycenter",
            "com.miui.permcenter.autostart.AutoStartManagementActivity")

        /**
         * MIUI keeps Autostart as a private app-op (10008) that no public API
         * reads. Asked by reflection; if MIUI ever hides that, we can't tell,
         * so it shows as not done and the user can check.
         */
        fun miuiAutostartAllowed(ctx: Context): Boolean = runCatching {
            val ops = ctx.getSystemService(android.app.AppOpsManager::class.java)
            val check = android.app.AppOpsManager::class.java.getMethod(
                "checkOpNoThrow", Int::class.javaPrimitiveType, Int::class.javaPrimitiveType, String::class.java)
            check.invoke(ops, 10008, android.os.Process.myUid(), ctx.packageName) == android.app.AppOpsManager.MODE_ALLOWED
        }.getOrDefault(false)

        fun appDetails(ctx: Context) = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${ctx.packageName}"),
        )

        private fun appNotificationSettings(ctx: Context) =
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, ctx.packageName)
    }
}
