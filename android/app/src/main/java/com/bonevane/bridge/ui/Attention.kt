@file:OptIn(androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class,
            androidx.compose.material3.ExperimentalMaterial3Api::class)

package com.bonevane.bridge.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.BatteryAlert
import androidx.compose.material.icons.rounded.BluetoothDisabled
import androidx.compose.material.icons.rounded.Cable
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material.icons.rounded.KeyOff
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.PowerSettingsNew
import androidx.compose.material.icons.rounded.RestartAlt
import androidx.compose.material.icons.rounded.WifiTethering
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.bonevane.bridge.turnOnBluetooth
import com.bonevane.bridge.Access
import com.bonevane.bridge.Health
import com.bonevane.bridge.KeyKeeper
import com.bonevane.bridge.Prefs
import com.bonevane.bridge.TunnelState
import kotlinx.coroutines.delay

// What needs you, one line each, under the mode card: worst first, the button
// on the right does the fixing, and more than three fold into "2 more".

/** One line. [fixed] is what it says for a moment once you've dealt with it. */
internal class Attention(
    val id: String,
    val error: Boolean,
    val icon: ImageVector,
    val title: String,
    val detail: String,
    val action: String,
    val fixed: String,
    val busy: String? = null,
    val onAction: () -> Unit,
)

/** Everything worth a line right now, worst first. */
internal fun attention(
    context: Context,
    mode: Mode,
    helper: HelperState,
    issues: List<Health.Issue>,
    accessItems: List<Access>,
    onGrant: (Access) -> Unit,
    onStart: () -> Unit,
    onStopEverything: () -> Unit,
    onCableHelp: (CableHelp) -> Unit,
): List<Attention> {
    val out = mutableListOf<Attention>()
    val setUp = Prefs.setupDone(context)
    val renewing = KeyKeeper.renewReport()
    fun access(id: String) = accessItems.firstOrNull { it.id == id && !it.granted }

    for (issue in issues) when (issue.code.substringBefore(':')) {
        "keylost", "nogrant" -> out += Attention(
            issue.code, true, Icons.Rounded.KeyOff, "Permission lost", "Mirroring can't start",
            "How to fix", "Permission is back", if (renewing == "busy") "Checking" else null,
        ) { onCableHelp(CableHelp.LOST) }
        "nolistener" -> out += Attention(
            "nolistener", true, Icons.Rounded.Notifications, "Notifications stopped", "Android isn't passing them on",
            "Fix", "Notifications are back",
        ) { runFix(context, Health.Fix.LISTENER) }
        "adbblocked" -> out += Attention(
            "adbblocked", true, Icons.Rounded.WifiTethering, "Turn on Wireless debugging", "Android wants you to do it, on Wi-Fi",
            "Open", "Ready", if (helper.starting) "Starting" else null,
        ) { runFix(context, Health.Fix.WIRELESS_DEBUGGING) }
        "keycheck", "keyexp" -> {
            val days = issue.code.substringAfter(':', "").toIntOrNull()
            out += Attention(
                "key", false, Icons.Rounded.Key,
                when {
                    issue.code == "keycheck" -> "Permission needs a check"
                    days == null || days < 0 -> "Permission may have ended"
                    days == 0 -> "Permission ends today"
                    else -> "Permission ends in ${days + 1} days"
                },
                when (renewing) {
                    "busy" -> "Renewing over Wi-Fi"
                    "nowifi" -> "Connect to Wi-Fi first"
                    "failed" -> "That didn't work, try again"
                    else -> "Renews over Wi-Fi"
                },
                "Renew", "Permission renewed", if (renewing == "busy") "Checking" else null,
            ) { runFix(context, Health.Fix.RENEW) }
        }
    }
    if (!setUp) out += Attention(
        "setup", false, Icons.Rounded.Cable, "Not set up yet", "Plug into a computer once",
        "Show how", "You're set up",
    ) { onCableHelp(CableHelp.ADD) }
    if (mode != Mode.OFF && TunnelState.bluetoothOff) out += Attention(
        "bluetooth", false, Icons.Rounded.BluetoothDisabled, "Bluetooth is off", "Nothing can sync",
        "Turn on", "Bluetooth is on",
    ) {
        turnOnBluetooth(context)
    }
    access("nearby")?.let {
        out += Attention("nearby", false, Icons.Rounded.BluetoothDisabled, "Nearby devices is off",
                         "Can't link over Bluetooth", "Allow", "Nearby devices is on") { onGrant(it) }
    }
    access("notifications")?.let {
        out += Attention("notifications", false, Icons.Rounded.Notifications, "Notifications are off",
                         "Computers can't show them", "Allow", "Notifications are on") { onGrant(it) }
    }
    // Typical after a restart: the setting says "ready", but the helper died
    // with the phone and may be waiting for Wi-Fi. Not when Bridge is Off or
    // paused: then a stopped helper is what was asked for.
    val paused = Prefs.pausedUntil(context) > System.currentTimeMillis()
    val canStart = setUp && !Prefs.keyLost(context) && !Prefs.needsWirelessDebugging(context) && !paused
    if (mode != Mode.OFF && canStart && ((Prefs.keepReady(context) && helper.alive == false) || helper.starting)) {
        out += Attention("helper", false, Icons.Rounded.RestartAlt, "Not ready yet",
                         if (helper.failed) "Connect to Wi-Fi, then try again" else "Usually after a restart",
                         "Start", "Ready", if (helper.starting) "Starting" else null, onStart)
    }
    // Off stops Bridge's service, but not its helper or USB debugging.
    if (setUp && mode == Mode.OFF && !TunnelState.mirroring && (helper.stopping || helper.alive == true || helper.usbDebugging)) {
        out += Attention("running", false, Icons.Rounded.PowerSettingsNew, "Not fully off",
                         "USB debugging is still on", "Stop", "Everything is off",
                         if (helper.stopping) "Stopping" else null, onStopEverything)
    }
    // Some phones never say these are granted, so once you've been to the
    // screen Bridge stops asking here. Settings › Permissions still lists them.
    access("battery")?.takeUnless { Prefs.accessOpened(context, it.id) }?.let {
        out += Attention("battery", false, Icons.Rounded.BatteryAlert, "Battery is restricted",
                         "Links may drop", "Allow", "Battery is unrestricted") { onGrant(it) }
    }
    access("autostart")?.takeUnless { Prefs.accessOpened(context, it.id) }?.let {
        out += Attention("autostart", false, Icons.Rounded.RestartAlt, if (Access.isXiaomi()) "${it.name} is off" else "Check ${it.name}",
                         if (Access.isXiaomi()) "Bridge can't run in the background" else "The phone may stop Bridge",
                         if (Access.isXiaomi()) "Turn on" else "Open", "${it.name} is on") { onGrant(it) }
    }
    access("status")?.takeUnless { Prefs.accessOpened(context, it.id) }?.let {
        out += Attention("status", false, Icons.Rounded.Notifications, "Status is hidden",
                         "You won't see when Bridge runs", "Allow", "Status is shown") { onGrant(it) }
    }
    return out.sortedByDescending { it.error }
}

private const val SHOWN = 3

@Composable
internal fun AttentionList(items: List<Attention>) {
    var all by remember { mutableStateOf(false) }
    // What you tapped, and what went away after that: those say "Fixed" briefly.
    val tapped = remember { mutableStateMapOf<String, String>() }
    val fixed = remember { mutableStateListOf<String>() }
    val ids = items.map { it.id }
    LaunchedEffect(ids) {
        for (id in tapped.keys.toList()) if (id !in ids) tapped.remove(id)?.let { fixed.add(it) }
    }
    LaunchedEffect(fixed.toList()) {
        if (fixed.isNotEmpty()) { delay(3_000); fixed.clear() }
    }
    if (items.isEmpty() && fixed.isEmpty()) return

    // Folding one line away would take as much room as showing it.
    val folds = items.size > SHOWN + 1
    val shown = if (folds && !all) items.take(SHOWN) else items
    val count = fixed.size + shown.size + if (folds) 1 else 0
    val scheme = MaterialTheme.colorScheme
    Column(
        verticalArrangement = Arrangement.spacedBy(2.dp),
        modifier = Modifier.animateContentSize(MaterialTheme.motionScheme.defaultSpatialSpec()),
    ) {
        fixed.forEachIndexed { i, text ->
            Surface(shape = tileShape(i, count), color = scheme.surfaceContainerHigh, modifier = Modifier.fillMaxWidth()) {
                Line({ ShapeBadge(MaterialShapes.Cookie9Sided, Icons.Rounded.Check, scheme.primary, scheme.onPrimary, 40.dp) },
                     text, "Fixed") {}
            }
        }
        shown.forEachIndexed { i, a ->
            // The card's own two colours swapped, so the badge and the button
            // stand out whatever palette the wallpaper gives. (Tertiary on its
            // own container was nearly invisible on some.)
            val accent = if (a.error) scheme.onErrorContainer else scheme.onTertiaryContainer
            val onAccent = if (a.error) scheme.errorContainer else scheme.tertiaryContainer
            Surface(
                shape = tileShape(fixed.size + i, count),
                color = if (a.error) scheme.errorContainer else scheme.tertiaryContainer,
                contentColor = if (a.error) scheme.onErrorContainer else scheme.onTertiaryContainer,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Line({ ShapeBadge(MaterialShapes.Cookie9Sided, a.icon, accent, onAccent, 40.dp) }, a.title, a.detail) {
                    if (a.busy != null) Row(verticalAlignment = Alignment.CenterVertically) {
                        LoadingIndicator(Modifier.size(24.dp), color = accent)
                        Spacer(Modifier.width(6.dp))
                        Text(a.busy, style = MaterialTheme.typography.labelLarge)
                    } else Button(
                        onClick = { tapped[a.id] = a.fixed; a.onAction() },
                        shapes = ButtonDefaults.shapes(),
                        contentPadding = PaddingValues(horizontal = 18.dp),
                        colors = ButtonDefaults.buttonColors(containerColor = accent, contentColor = onAccent),
                    ) { Text(a.action, maxLines = 1) }
                }
            }
        }
        if (folds) Surface(shape = tileShape(count - 1, count), color = scheme.surfaceContainerHigh, modifier = Modifier.fillMaxWidth()) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.clickable { all = !all }.padding(horizontal = 20.dp, vertical = 13.dp),
            ) {
                Text(if (all) "Show less" else "${items.size - SHOWN} more", style = MaterialTheme.typography.titleSmall,
                     modifier = Modifier.weight(1f))
                Icon(if (all) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore, null, tint = scheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
private fun Line(badge: @Composable () -> Unit, title: String, detail: String, end: @Composable () -> Unit) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.heightIn(min = 72.dp).padding(start = 16.dp, end = 14.dp, top = 10.dp, bottom = 10.dp),
    ) {
        badge()
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(detail, style = MaterialTheme.typography.bodySmall)
        }
        Spacer(Modifier.width(10.dp))
        end()
    }
}

// MARK: - Sheets

/** Why the cable sheet is open: a new computer, or a permission to get back. */
internal enum class CableHelp { ADD, LOST }

@Composable
internal fun CableSheet(why: CableHelp, onDismiss: () -> Unit) {
    val context = LocalContext.current
    Sheet(if (why == CableHelp.ADD) "Add with a cable" else "Get the permission back", onDismiss) {
        Steps(
            "Plug into your computer" to "Only until this is done",
            "Click Set Up Over USB" to "In Bridge on the computer",
            "Tap Allow when Android asks" to "Tick “Always allow from this computer” too",
        )
        SheetButton(if (why == CableHelp.ADD) "Got it" else "Check again") {
            if (why == CableHelp.LOST) runFix(context, Health.Fix.CHECK_KEY)
            onDismiss()
        }
    }
}

/**
 * Android greys out Notification access for apps from outside a store, with
 * nothing on that screen to say how to get past it. So, before going there:
 */
@Composable
internal fun RestrictedSheet(onOpen: () -> Unit, onAppInfo: () -> Unit, onDismiss: () -> Unit) {
    Sheet("If the switch is grey", onDismiss) {
        Steps(
            "Tap the grey switch once" to "Android has to refuse it first",
            "Allow restricted settings" to "In App info, under ⋮ at the top",
            "Come back and turn it on" to "Bridge shows a tick when it worked",
        )
        SheetButton("Open the switch") { onOpen() }
        androidx.compose.material3.TextButton(onClick = onAppInfo, modifier = Modifier.fillMaxWidth()) { Text("App info") }
    }
}

@Composable
internal fun Sheet(title: String, onDismiss: () -> Unit, content: @Composable () -> Unit) {
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
    ) {
        Column(
            Modifier.padding(start = 24.dp, end = 24.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            Text(title, style = MaterialTheme.typography.titleLarge)
            content()
        }
    }
}

@Composable
internal fun SheetButton(label: String, onClick: () -> Unit) = Button(
    onClick = onClick, shapes = ButtonDefaults.shapes(), modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
) { Text(label) }

// MARK: - Fixing

internal fun runFix(context: Context, fix: Health.Fix) {
    when (fix) {
        Health.Fix.RENEW, Health.Fix.CHECK_KEY -> {
            val started = KeyKeeper.renew(context, reason = "asked on the phone")
            Toast.makeText(context,
                if (!started) "Already checking" else if (KeyKeeper.currentWifi(context) == null) "Connect to Wi-Fi first" else "Checking…",
                Toast.LENGTH_SHORT).show()
        }
        else -> Health.intentFor(context, fix)?.let { intent ->
            runCatching { context.startActivity(intent) }
                .recoverCatching {
                    context.startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:${context.packageName}")))
                }
        }
    }
}
