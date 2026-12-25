package com.bonevane.bridge.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.BatteryAlert
import androidx.compose.material.icons.rounded.Bluetooth
import androidx.compose.material.icons.rounded.Bolt
import androidx.compose.material.icons.rounded.BugReport
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.DoNotDisturbOn
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.NotificationsActive
import androidx.compose.material.icons.rounded.RestartAlt
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Smartphone
import androidx.compose.material.icons.rounded.VolumeOff
import androidx.compose.material.icons.rounded.VpnKey
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.bonevane.bridge.Access
import com.bonevane.bridge.NotificationFilter
import com.bonevane.bridge.Prefs
import com.bonevane.bridge.Report
import com.bonevane.bridge.TunnelState
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

// The pages behind the home screen: Notifications, Settings, and the two
// inside Settings (Permissions and Activity log).

/** Which notifications reach your computers. */
@Composable
internal fun NotificationsPage(tick: Int, onBack: () -> Unit) = Page("Notifications", onBack) {
    val context = LocalContext.current
    var skipSilent by remember { mutableStateOf(Prefs.skipSilent(context)) }
    var skipOpen by remember { mutableStateOf(Prefs.skipOpenOnMac(context)) }
    val apps = remember(tick) { Prefs.seenApps(context).toList().sortedBy { it.second.lowercase() } }
    val open = NotificationFilter.openOnMac
    Section {
        item {
            SwitchRow(Icons.Rounded.VolumeOff, "Skip silent ones", "No sound or pop-up on the phone", skipSilent) {
                skipSilent = it; Prefs.setSkipSilent(context, it)
            }
        }
        item {
            SwitchRow(Icons.Rounded.Laptop, "Skip apps open on computer", "WhatsApp already shows its own", skipOpen) {
                skipOpen = it; Prefs.setSkipOpenOnMac(context, it)
            }
        }
    }
    Section("Apps") {
        if (apps.isEmpty()) item { BaseRow(null, "None yet", "Apps show up here after their first notification") }
        apps.forEach { (pkg, label) ->
            item {
                var on by remember(pkg) { mutableStateOf(Prefs.appMirrored(context, pkg)) }
                SwitchRow(null, label, if (pkg in open) "Open on your computer" else null, on) {
                    on = it; Prefs.setAppMirrored(context, pkg, it)
                }
            }
        }
    }
}

@Composable
internal fun SettingsPage(
    tick: Int, version: String, actions: Actions, accessItems: List<Access>,
    onBack: () -> Unit, onPermissions: () -> Unit, onLog: () -> Unit, onReport: () -> Unit,
) = Page("Settings", onBack) {
    val context = LocalContext.current
    var keepReady by remember(tick) { mutableStateOf(Prefs.keepReady(context)) }
    var autostart by remember { mutableStateOf(Prefs.autostart(context)) }
    var newIdentity by remember { mutableStateOf(false) }

    Section("Connection") {
        item {
            SwitchRow(Icons.Rounded.Bolt, "Keep ready",
                      if (keepReady) "Connect any time, from anywhere" else "Starting again needs Wi-Fi", keepReady) {
                keepReady = it; actions.setKeepReady(it)
            }
        }
        item { SwitchRow(Icons.Rounded.RestartAlt, "Start after reboot", null, autostart) { autostart = it; actions.setAutostart(it) } }
        item { ActionRow(Icons.Rounded.DoNotDisturbOn, "Status notification", "Silence or minimise it", actions.statusNotificationSettings) }
    }
    Section("USB debugging") { keyRows(tick) }
    Section("Bridge") {
        updateRows(tick)
        item {
            val allowed = accessItems.count { it.granted }
            ActionRow(Icons.Rounded.CheckCircle, "Permissions",
                      if (allowed == accessItems.size) "All $allowed allowed" else "$allowed of ${accessItems.size} allowed", onPermissions)
        }
        item { ActionRow(Icons.Rounded.VpnKey, "New identity", "Unpairs every computer", { newIdentity = true }) }
        item { ActionRow(Icons.Rounded.Description, "Activity log", null, onLog) }
        item { ActionRow(Icons.Rounded.BugReport, "Report a problem", null, onReport) }
    }
    About(version, actions.openLink)

    if (newIdentity) AlertDialog(
        onDismissRequest = { newIdentity = false },
        icon = { Icon(Icons.Rounded.VpnKey, null) },
        title = { Text("Unpair every computer?") },
        text = { Text("Bridge gets a new ticket, and each computer has to be set up again.") },
        confirmButton = { TextButton(onClick = { newIdentity = false; actions.newIdentity() }) { Text("Unpair all") } },
        dismissButton = { TextButton(onClick = { newIdentity = false }) { Text("Cancel") } },
    )
}

@Composable
private fun About(version: String, onOpen: (String) -> Unit) {
    val style = MaterialTheme.typography.bodySmall
    val quiet = MaterialTheme.colorScheme.onSurfaceVariant
    Row(
        horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
    ) {
        Text("$version ·", style = style, color = quiet)
        Text("Bonevane", style = style, color = MaterialTheme.colorScheme.primary,
             modifier = Modifier.clickable { onOpen("https://github.com/Bonevane") })
        Text("·", style = style, color = quiet)
        Text("bonevane.dev", style = style, color = MaterialTheme.colorScheme.primary,
             modifier = Modifier.clickable { onOpen("https://bonevane.dev") })
    }
}

@Composable
internal fun PermissionsPage(tick: Int, items: List<Access>, onGrant: (Access) -> Unit, onBack: () -> Unit) =
    Page("Permissions", onBack) {
        Section { items.forEach { access -> item { AccessRow(access, tick, onGrant) } } }
    }

internal fun accessIcon(id: String): ImageVector = when (id) {
    "status" -> Icons.Rounded.Notifications
    "notifications" -> Icons.Rounded.NotificationsActive
    "nearby" -> Icons.Rounded.Bluetooth
    "battery" -> Icons.Rounded.BatteryAlert
    else -> Icons.Rounded.RestartAlt
}

/** One permission: a tick when it's allowed, else a button that goes straight to where it is. */
@Composable
internal fun AccessRow(item: Access, tick: Int, onGrant: (Access) -> Unit) {
    val context = LocalContext.current
    @Suppress("UNUSED_VARIABLE") val t = tick
    // Asked for and still "no": some phones never report these two as allowed.
    val unsure = !item.granted && (item.id == "battery" || item.id == "autostart") && Prefs.accessOpened(context, item.id)
    BaseRow(accessIcon(item.id), item.name, if (unsure) "This phone may not say if it's on" else item.why,
            onClick = { onGrant(item) }) {
        when {
            item.granted -> Icon(Icons.Rounded.CheckCircle, "Allowed", tint = MaterialTheme.colorScheme.primary)
            unsure -> Text("Opened", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            else -> FilledTonalButton(onClick = { onGrant(item) }) { Text("Allow") }
        }
    }
}

/** Tell Bridge's maker what's wrong. Nothing goes anywhere until you tap Send. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ReportPage(onBack: () -> Unit) = Page("Report a problem", onBack) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var message by rememberSaveable { mutableStateOf("") }
    var contact by rememberSaveable { mutableStateOf("") }
    var withLog by rememberSaveable { mutableStateOf(true) }
    var sending by remember { mutableStateOf(false) }
    var refused by remember { mutableStateOf(false) }
    /** The title once it's gone, or kept for later. */
    var done by rememberSaveable { mutableStateOf<String?>(null) }

    done?.let { title ->
        Section { item { BaseRow(Icons.Rounded.CheckCircle, title, if (contact.isBlank()) null else "You may get a reply") } }
        SheetButton("Done", onBack)
        return@Page
    }
    OutlinedTextField(message, { message = it.take(5000) }, Modifier.fillMaxWidth(), label = { Text("What went wrong?") },
                      minLines = 5, shape = MaterialTheme.shapes.large, enabled = !sending)
    OutlinedTextField(contact, { contact = it.take(200) }, Modifier.fillMaxWidth(), label = { Text("Email or username, for a reply") },
                      supportingText = { Text("Optional") }, singleLine = true, shape = MaterialTheme.shapes.large, enabled = !sending)
    Section {
        item { SwitchRow(Icons.Rounded.Description, "Include the activity log", "May contain names of apps, files and devices", withLog) { withLog = it } }
        item { BaseRow(Icons.Rounded.Smartphone, "Also sent", Report.facts(context)) }
    }
    if (refused) Text("Couldn't send it. Try a shorter text", color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(horizontal = 12.dp))
    Button(
        onClick = {
            sending = true; refused = false
            scope.launch {
                when (withContext(Dispatchers.IO) { Report.send(context, message.trim(), contact.trim(), withLog) }) {
                    Report.Outcome.SENT -> done = "Sent, thank you"
                    Report.Outcome.KEPT -> done = "Saved. Bridge sends it when it can"
                    Report.Outcome.REFUSED -> refused = true
                }
                sending = false
            }
        },
        enabled = message.isNotBlank() && !sending, shapes = ButtonDefaults.shapes(),
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
    ) { Text(if (sending) "Sending…" else "Send") }
}

@Composable
internal fun LogPage(tick: Int, actions: Actions, onBack: () -> Unit) = Page(
    "Activity log", onBack,
    actions = { IconButton(onClick = actions.shareLog) { Icon(Icons.Rounded.Share, "Share the log") } },
) {
    @Suppress("UNUSED_VARIABLE") val t = tick
    Text(TunnelState.status, style = MaterialTheme.typography.titleMedium, modifier = Modifier.padding(horizontal = 12.dp))
    SelectionContainer {
        Text(
            TunnelState.logText().takeLast(12_000),
            style = MaterialTheme.typography.bodySmall,
            fontFamily = FontFamily.Monospace,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 12.dp),
        )
    }
}
