package com.bonevane.bridge

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * What some makers add on top of Android that gets in Bridge's way: a second
 * switch for USB debugging, and one that decides which apps may run in the
 * background. Xiaomi's were tried on a real phone; the others come from those
 * makers' and other apps' guides, so every step says "if", and none blocks.
 */
enum class Brand(
    private vararg val names: String,
    /** The maker's word for "may run in the background"; null if it has no such switch. */
    val background: String? = null,
    /** Its screens, newest first. They move around, so App info is always the last resort. */
    private val screens: List<Pair<String, String>> = emptyList(),
) {
    XIAOMI("xiaomi", "redmi", "poco", background = "Autostart", screens = listOf(
        "com.miui.securitycenter" to "com.miui.permcenter.autostart.AutoStartManagementActivity")),
    // App info has it under Battery usage; the list of all apps isn't open to others.
    OPPO("oppo", "realme", "oneplus", background = "Auto-launch"),
    VIVO("vivo", "iqoo", background = "Autostart", screens = listOf(
        "com.vivo.permissionmanager" to "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
        "com.iqoo.secure" to "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager")),
    HUAWEI("huawei", background = "App launch", screens = listOf(
        "com.huawei.systemmanager" to "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
        "com.huawei.systemmanager" to "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity")),
    HONOR("honor", background = "App launch", screens = listOf(
        "com.hihonor.systemmanager" to "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity")),
    TRANSSION("infinix", "tecno", "itel", background = "Auto-start", screens = listOf(
        "com.transsion.phonemaster" to "com.cyin.himgr.autostart.AutoStartActivity")),
    SAMSUNG("samsung"),
    MEIZU("meizu"),
    OTHER;

    fun backgroundScreens(ctx: Context): List<Intent> =
        screens.map { (app, screen) -> Intent().setComponent(ComponentName(app, screen)) } + Access.appDetails(ctx)

    /** The second switch in Developer options: what to do, and where or why. */
    val debuggingStep: Pair<String, String>? get() = when (this) {
        XIAOMI -> "Turn on USB debugging (Security settings)" to "In Developer options too. Xiaomi asks for a SIM and a Mi account"
        OPPO -> "Turn on “Disable permission monitoring”" to "At the end of Developer options, if it's there"
        HUAWEI, HONOR -> "Turn on “Allow ADB debugging in charge only mode”" to "In Developer options too, if it's there"
        MEIZU -> "Turn off “Flyme payment protection”" to "In Developer options too, if it's there"
        else -> null
    }

    companion object {
        /** This phone's. The brand first: Realme and OnePlus phones may name Oppo as the maker. */
        val current: Brand by lazy {
            val here = listOf(Build.BRAND, Build.MANUFACTURER).map { it.lowercase() }
            entries.firstOrNull { brand -> brand.names.any { it in here } } ?: OTHER
        }
    }
}
