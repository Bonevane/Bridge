@file:OptIn(androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package com.bonevane.bridge.ui

import android.content.Intent
import android.net.Uri
import android.text.format.DateUtils
import android.widget.Toast
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.toShape
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material.icons.rounded.KeyOff
import androidx.compose.material.icons.rounded.LockOpen
import androidx.compose.material.icons.rounded.Password
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.SystemUpdate
import androidx.compose.material.icons.rounded.Update
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.bonevane.bridge.Health
import androidx.compose.material.icons.rounded.PowerSettingsNew
import com.bonevane.bridge.KeyKeeper
import com.bonevane.bridge.Prefs
import com.bonevane.bridge.Updater
import com.bonevane.bridge.Updater.State

// Bridge's own updates, and the settings that need an explanation before they
// turn on (each asks once, in a dialog that says what it costs).

// MARK: - The update card

/**
 * Shows only while an update is in play: available, downloading, waiting,
 * installing, or stuck. Material 3 Expressive: a burst-shaped badge, the
 * percentage large over a wavy progress bar (flat while paused), the
 * morphing loading indicator while it checks or installs, and
 * shape-morphing buttons. "Later" hides it until the app is next opened;
 * the Updates section still lists the version.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun UpdateCard(tick: Int) {
    val context = LocalContext.current
    @Suppress("UNUSED_VARIABLE") val t = tick
    val state = Updater.state
    val release = Updater.release() ?: return
    var later by remember { mutableStateOf("") }
    if (state is State.Available && later == release.version) return
    var showNotes by remember { mutableStateOf(false) }

    val scheme = MaterialTheme.colorScheme
    val failed = state is State.Failed
    val accent = if (failed) scheme.error else scheme.primary
    val onAccent = if (failed) scheme.onError else scheme.onPrimary
    Surface(
        shape = RoundedCornerShape(28.dp),
        color = if (failed) scheme.errorContainer else scheme.secondaryContainer,
        contentColor = if (failed) scheme.onErrorContainer else scheme.onSecondaryContainer,
        modifier = Modifier.fillMaxWidth().animateContentSize(MaterialTheme.motionScheme.defaultSpatialSpec()),
    ) {
        Column(Modifier.padding(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                ShapeBadge(if (failed) MaterialShapes.Cookie9Sided else MaterialShapes.SoftBurst,
                           if (failed) Icons.Rounded.ErrorOutline else Icons.Rounded.SystemUpdate, accent, onAccent)
                Column(Modifier.weight(1f)) {
                    Text(
                        when (state) {
                            is State.Downloading -> "Downloading"
                            is State.Paused -> "Paused"
                            is State.Verifying -> "Checking the download"
                            is State.Installing, is State.Confirming -> "Installing"
                            is State.Failed -> "Didn't install"
                            else -> "Update available"
                        },
                        style = MaterialTheme.typography.titleLargeEmphasized,
                    )
                    Text("Bridge ${release.version} · you have ${Updater.currentVersion(context)}",
                         style = MaterialTheme.typography.labelLarge)
                }
            }

            when (state) {
                is State.Downloading, is State.Paused -> {
                    val done = if (state is State.Downloading) state.done else (state as State.Paused).done
                    val total = if (state is State.Downloading) state.total else (state as State.Paused).total
                    val fraction = if (total > 0) (done.toFloat() / total).coerceIn(0f, 1f) else 0f
                    Row(verticalAlignment = Alignment.Bottom) {
                        Text("${(fraction * 100).toInt()}%", style = MaterialTheme.typography.headlineMediumEmphasized)
                        Spacer(Modifier.weight(1f))
                        Text(
                            "${mb(done)} of ${mb(total)}" +
                                if (state is State.Downloading && state.perSecond > 0) " · ${mb(state.perSecond)}/s" else "",
                            style = MaterialTheme.typography.labelMedium,
                        )
                    }
                    LinearWavyProgressIndicator(
                        progress = { fraction },
                        // The wave is the motion; a paused download lies flat.
                        amplitude = { if (state is State.Downloading) 1f else 0f },
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (state is State.Paused && state.reason != null) {
                        Text(state.reason, style = MaterialTheme.typography.bodySmall)
                    }
                }
                is State.Verifying, is State.Installing -> Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    LoadingIndicator(Modifier.size(40.dp))
                    Text(
                        if (state is State.Verifying) "Making sure it's intact and really Bridge…"
                        else "Bridge stops, updates and starts again by itself in a few seconds.",
                        style = MaterialTheme.typography.bodyMedium,
                    )
                }
                is State.Confirming -> Text("Confirm the install in the window Android shows. Bridge starts again by itself afterwards.", style = MaterialTheme.typography.bodyMedium)
                is State.NeedsPermission -> Text("Allow Bridge to install apps, then come back and tap Install. It's only used for Bridge's own updates.", style = MaterialTheme.typography.bodyMedium)
                is State.Failed -> Text(state.message, style = MaterialTheme.typography.bodyMedium)
                else -> Text("Installing restarts Bridge for a few seconds; it comes back in the same mode.", style = MaterialTheme.typography.bodyMedium)
            }

            if (release.notes.isNotBlank()) {
                TextButton(
                    onClick = { showNotes = !showNotes },
                    shapes = ButtonDefaults.shapes(),
                    contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 0.dp),
                ) {
                    Text(if (showNotes) "Hide what's new" else "What's new")
                }
                AnimatedVisibility(showNotes) {
                    Surface(
                        shape = RoundedCornerShape(20.dp),
                        color = scheme.surface.copy(alpha = 0.55f),
                        contentColor = scheme.onSurface,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(plainNotes(release.notes), style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(16.dp))
                    }
                }
            }

            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                @Composable fun Primary(label: String, onClick: () -> Unit) = Button(
                    onClick = onClick, shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.buttonColors(containerColor = accent, contentColor = onAccent),
                ) { Text(label) }
                @Composable fun Secondary(label: String, onClick: () -> Unit) =
                    OutlinedButton(onClick = onClick, shapes = ButtonDefaults.shapes()) { Text(label) }
                when (state) {
                    is State.Available -> { Primary("Update") { Updater.start(context) }; Secondary("Later") { later = release.version } }
                    is State.Downloading -> { Primary("Pause") { Updater.pause(context) }; Secondary("Cancel") { Updater.cancel(context) } }
                    is State.Paused -> { Primary("Resume") { Updater.start(context) }; Secondary("Cancel") { Updater.cancel(context) } }
                    is State.NeedsPermission -> {
                        Primary("Allow") {
                            runCatching {
                                context.startActivity(Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:${context.packageName}")))
                            }
                        }
                        Secondary("Install") { Updater.start(context) }
                    }
                    is State.Confirming -> Secondary("Show it again") { Updater.start(context) }
                    is State.Failed -> { Primary("Try again") { Updater.start(context) }; Secondary("Discard") { Updater.cancel(context) } }
                    else -> {}
                }
            }
        }
    }
}

private fun mb(bytes: Long): String = "%.1f MB".format(bytes / 1_048_576.0)

/** Release notes are Markdown; on the phone they read better without the markup. */
private fun plainNotes(md: String): String = md
    .replace(Regex("\\*\\*(.+?)\\*\\*"), "$1")
    .replace(Regex("(?m)^#+\\s*"), "")
    .replace(Regex("(?m)^[*-] "), "• ")
    .replace(Regex("\\[(.+?)]\\((.+?)\\)"), "$1")
    .take(2_000)

// MARK: - Settings rows

/** Automatic checks, and "Check now" with what it found. */
fun SectionScope.updateRows(tick: Int) {
    item { AutoUpdateRow() }
    item { CheckNowRow(tick) }
}

@Composable
private fun AutoUpdateRow() {
    val context = LocalContext.current
    var auto by remember { mutableStateOf(Prefs.updateChecks(context)) }
    SwitchRow(Icons.Rounded.Update, "Check for updates daily", "Nothing installs until you tap Update", auto) {
        auto = it; Prefs.setUpdateChecks(context, it)
    }
}

@Composable
private fun CheckNowRow(tick: Int) {
    val context = LocalContext.current
    @Suppress("UNUSED_VARIABLE") val t = tick
    val checkedAt = Prefs.updateCheckedAt(context)
    val ago = if (checkedAt > 0) relative(checkedAt) else null
    val detail = when (val s = Updater.state) {
        is State.Checking -> "Checking…"
        is State.Failed -> if (s.release == null) s.message else "Bridge ${s.release.version} didn't install"
        is State.UpToDate -> "Up to date" + (ago?.let { " · checked $it" } ?: "")
        is State.Idle -> ago?.let { "Last checked $it" } ?: "Not checked yet"
        else -> Updater.release()?.let { "Bridge ${it.version} is available" } ?: "Checking…"
    }
    ActionRow(Icons.Rounded.Refresh, "Check now", detail, onClick = {
        val r = Updater.release()
        if (r != null && Updater.state is State.Available) Updater.start(context)
        else Updater.check(context, manual = true)
    })
}

/** "3 minutes ago", "yesterday", "Oct 9": words in lower case, to go inside a line, but not months. */
internal fun relative(time: Long): String {
    val now = System.currentTimeMillis()
    val text = DateUtils.getRelativeTimeSpanString(time, now, DateUtils.MINUTE_IN_MILLIS).toString()
    return if (now - time < 2 * DateUtils.DAY_IN_MILLIS) text.replaceFirstChar { it.lowercase() } else text
}

/** How Bridge's own debugging permission is doing (tap to renew), and the opt-in that stops all of them expiring. */
fun SectionScope.keyRows(tick: Int) {
    item { KeyStatusRow(tick) }
    item { KeyForeverRow(tick) }
}

@Composable
private fun KeyStatusRow(tick: Int) {
    val context = LocalContext.current
    @Suppress("UNUSED_VARIABLE") val t = tick
    val now = System.currentTimeMillis()
    val expires = KeyKeeper.expiresAt(context)
    val detail = when {
        KeyKeeper.renewReport() == "busy" -> "Renewing…"
        !KeyKeeper.applies(context) -> "Comes with Set Up Over USB"
        Prefs.keyLost(context) -> "Lost: set up over USB again"
        KeyKeeper.isForever(context) -> "Never ends"
        Prefs.keyUsedAt(context) == 0L -> "Tap to check it over Wi-Fi"
        expires == null -> "Used ${relative(Prefs.keyUsedAt(context))}"
        expires > now -> "${days(expires - now)} left, renews itself"
        else -> "May have ended, tap to renew"
    }
    ActionRow(Icons.Rounded.Key, "Bridge's permission", detail, onClick = {
        runFix(context, com.bonevane.bridge.Health.Fix.RENEW)
    })
}

private fun days(ms: Long): String {
    val d = (ms / 86_400_000L).toInt()
    return when { d < 1 -> "Less than a day"; d == 1 -> "1 day"; else -> "$d days" }
}

@Composable
private fun KeyForeverRow(tick: Int) {
    val context = LocalContext.current
    var forever by remember(tick) { mutableStateOf(KeyKeeper.isForever(context)) }
    ConfirmedSwitch(
        icon = Icons.Rounded.KeyOff,
        label = "Never let permissions expire",
        detail = "For every computer you've allowed",
        checked = forever,
        question = "Keep every permission for ever?",
        warning = "This is Android's own setting. It covers every computer you ever tapped “Always allow” for, " +
            "a work laptop or a repair shop too.\n\n" +
            "Bridge doesn't need it: it renews its own permission. If you uninstall Bridge, turn this off first.",
        confirm = "Keep for ever",
    ) { on ->
        KeyKeeper.setForever(context, on)?.let { Toast.makeText(context, it, Toast.LENGTH_LONG).show() } ?: run { forever = on }
    }
}

/** "Open apps while locked": see LockGate. */
@Composable
internal fun AppsWhileLockedRow(tick: Int) {
    val context = LocalContext.current
    if (!Prefs.canOpenWhileLocked) {
        BaseRow(Icons.Rounded.LockOpen, "Open apps while locked", "Needs Android 13 or newer")
        return
    }
    var on by remember(tick) { mutableStateOf(Prefs.appsWhileLocked(context)) }
    ConfirmedSwitch(
        icon = Icons.Rounded.LockOpen,
        label = "Open apps while locked",
        detail = "On a computer, without the PIN",
        checked = on,
        question = "Open apps without the PIN?",
        warning = "Anyone at one of your computers could open the apps on this phone while it's locked, " +
            "messages and email too.\n\nMirroring the whole phone still asks for your PIN.",
        confirm = "Turn on",
    ) { value ->
        on = value
        Prefs.setAppsWhileLocked(context, value)
        tellComputers()
    }
}

/** Sign-in codes on your computers: from texts and email, and Authenticator's. */
@Composable
internal fun ShareCodesRow(tick: Int) {
    val context = LocalContext.current
    var on by remember(tick) { mutableStateOf(Prefs.shareCodes(context)) }
    ConfirmedSwitch(
        icon = Icons.Rounded.Password,
        label = "Auth codes",
        detail = "From texts, email and Authenticator",
        checked = on,
        question = "Share auth codes?",
        warning = "Your computers will see sign-in codes from texts and email, and can read Google Authenticator, " +
            "even while this phone is locked.\n\nAnyone at one of those computers could sign in to your accounts with them.",
        confirm = "Turn on",
    ) { value ->
        on = value
        Prefs.setShareCodes(context, value)
        if (!value) com.bonevane.bridge.Codes.forget()
        tellComputers()
    }
}

private fun tellComputers() {
    Thread { com.bonevane.bridge.TunnelService.current?.ble?.sendStatus() }.start()
}

/** A switch that asks once before it turns on, and not before it turns off. */
@Composable
private fun ConfirmedSwitch(
    icon: ImageVector, label: String, detail: String, checked: Boolean,
    question: String, warning: String, confirm: String, onChange: (Boolean) -> Unit,
) {
    var asking by remember { mutableStateOf(false) }
    SwitchRow(icon, label, detail, checked) { on -> if (on) asking = true else onChange(false) }
    if (asking) AlertDialog(
        onDismissRequest = { asking = false },
        icon = { Icon(icon, null) },
        title = { Text(question) },
        text = { Text(warning) },
        confirmButton = { TextButton(onClick = { asking = false; onChange(true) }) { Text(confirm) } },
        dismissButton = { TextButton(onClick = { asking = false }) { Text("Cancel") } },
    )
}
