@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class,
            androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package com.bonevane.bridge.ui

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Bluetooth
import androidx.compose.material.icons.rounded.BluetoothDisabled
import androidx.compose.material.icons.rounded.Cable
import androidx.compose.material.icons.rounded.CastConnected
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.DesktopWindows
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.PauseCircle
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Public
import androidx.compose.material.icons.rounded.RadioButtonUnchecked
import androidx.compose.material.icons.rounded.RemoveCircle
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.bonevane.bridge.Access
import com.bonevane.bridge.AdbToggle
import com.bonevane.bridge.DaemonManager
import com.bonevane.bridge.Health
import com.bonevane.bridge.NotificationRelay
import com.bonevane.bridge.Prefs
import com.bonevane.bridge.R
import com.bonevane.bridge.TunnelState
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * The phone can be in one of three modes, and the home screen is built around
 * making that obvious:
 *  - [OFF]: nothing runs. No Bluetooth, no tunnel, no battery cost.
 *  - [NEARBY]: Bluetooth only. Notifications and clipboard reach a computer in
 *    the same room; costs nothing on the network.
 *  - [ANYWHERE]: Bluetooth plus the internet tunnel, so a computer can mirror
 *    the phone from any network.
 */
enum class Mode { OFF, NEARBY, ANYWHERE }

/** What the screens can ask for; [com.bonevane.bridge.MainActivity] does it. */
class Actions(
    val setMode: (Mode) -> Unit,
    val copyTicket: () -> Unit,
    val getReady: () -> Unit,
    val pause: () -> Unit,
    val resume: () -> Unit,
    val turnDebuggingOff: () -> Unit,
    val stopEverything: () -> Unit,
    val stopMirroring: () -> Unit,
    val setKeepReady: (Boolean) -> Unit,
    val setAutostart: (Boolean) -> Unit,
    val statusNotificationSettings: () -> Unit,
    val shareLog: () -> Unit,
    val newIdentity: () -> Unit,
    val grant: (Access) -> Unit,
    val appInfo: () -> Unit,
    val openLink: (String) -> Unit,
)

/** The helper (a separate process) and USB debugging, as the screen last saw them. */
class HelperState {
    /** Null until it has been asked once. */
    var alive by mutableStateOf<Boolean?>(null)
    var usbDebugging by mutableStateOf(false)
    /** Starting takes ~10 s, stopping a couple: a spinner until it's true. */
    var starting by mutableStateOf(false)
    var stopping by mutableStateOf(false)
    var failed by mutableStateOf(false)
}

private enum class Screen { SETUP, HOME, NOTIFICATIONS, SETTINGS, PERMISSIONS, LOG, REPORT }

/** Everything the phone app shows. */
@Composable
fun BridgeScreen(actions: Actions, version: String, accessItems: List<Access>) {
    val context = LocalContext.current
    // TunnelState is a plain observable object shared with the service; this
    // turns its listener into Compose state.
    var tick by remember { mutableIntStateOf(0) }
    DisposableEffect(Unit) {
        val listener: () -> Unit = { tick++ }
        TunnelState.addListener(listener)
        onDispose { TunnelState.removeListener(listener) }
    }
    val mode = when {
        !TunnelState.running -> Mode.OFF
        // The one that was chosen, as the computers show it. Not whether the tunnel
        // is up: mirroring from Nearby brings it up too, for as long as it lasts.
        Prefs.tunnelEnabled(context) -> Mode.ANYWHERE
        else -> Mode.NEARBY
    }
    val helper = rememberHelper(tick, mode)

    var screen by rememberSaveable { mutableStateOf(if (Prefs.onboarded(context)) Screen.HOME else Screen.SETUP) }
    var restricted by remember { mutableStateOf<Access?>(null) }
    val grant: (Access) -> Unit = { access ->
        if (access.id == "notifications" && Access.mayBeRestricted(context)) restricted = access else actions.grant(access)
    }
    fun parent() = when (screen) {
        Screen.SETUP, Screen.HOME -> null
        Screen.PERMISSIONS, Screen.LOG, Screen.REPORT -> Screen.SETTINGS
        else -> Screen.HOME
    }
    fun back() { parent()?.let { screen = it } }

    Pages(
        page = screen,
        parent = parent(),
        onBack = { screen = it },
        deeper = { from, to -> to.ordinal > from.ordinal },
    ) { shown ->
        when (shown) {
            Screen.SETUP -> SetupScreen(tick, accessItems, grant, onCopyTicket = actions.copyTicket, onDone = { Prefs.setOnboarded(context); screen = Screen.HOME })
            Screen.HOME -> Home(tick, mode, helper, actions, accessItems, grant,
                                onNotifications = { screen = Screen.NOTIFICATIONS }, onSettings = { screen = Screen.SETTINGS })
            Screen.NOTIFICATIONS -> NotificationsPage(tick, ::back)
            Screen.SETTINGS -> SettingsPage(tick, version, actions, accessItems, ::back,
                                            onPermissions = { screen = Screen.PERMISSIONS }, onLog = { screen = Screen.LOG },
                                            onReport = { screen = Screen.REPORT })
            Screen.PERMISSIONS -> PermissionsPage(tick, accessItems, grant, ::back)
            Screen.LOG -> LogPage(tick, actions, ::back)
            Screen.REPORT -> ReportPage(::back)
        }
    }
    restricted?.let { access ->
        RestrictedSheet(
            onOpen = { restricted = null; actions.grant(access) },
            onAppInfo = { actions.appInfo() },
            onDismiss = { restricted = null },
        )
    }
}

/**
 * Watches the helper, a process of its own: the only way to know it's alive is
 * to knock on its port. Only while this screen is actually in front of you: a
 * plain LaunchedEffect kept knocking every 5 s for as long as the screen
 * existed, in the background and with the phone's screen off (measured: 67 hours).
 */
@Composable
private fun rememberHelper(tick: Int, mode: Mode): HelperState {
    val context = LocalContext.current
    val helper = remember { HelperState() }
    suspend fun look() {
        helper.alive = withContext(Dispatchers.IO) { DaemonManager.isDaemonAlive() }
        helper.usbDebugging = withContext(Dispatchers.IO) { AdbToggle.isEnabled(context) }
    }
    LaunchedEffect(helper.starting) {
        if (!helper.starting) return@LaunchedEffect
        helper.failed = false
        for (attempt in 1..30) {
            delay(1_000)
            look()
            if (helper.alive == true) break
        }
        helper.failed = helper.alive != true
        helper.starting = false
    }
    LaunchedEffect(helper.stopping) {
        if (!helper.stopping) return@LaunchedEffect
        for (attempt in 1..20) {        // USB debugging takes a couple of seconds to go down
            delay(500)
            look()
            if (helper.alive != true && !helper.usbDebugging) break
        }
        helper.stopping = false
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(tick, mode, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (true) { look(); delay(5_000) }
        }
    }
    return helper
}

// MARK: - Home

@Composable
private fun Home(
    tick: Int, mode: Mode, helper: HelperState, actions: Actions, accessItems: List<Access>,
    onGrant: (Access) -> Unit, onNotifications: () -> Unit, onSettings: () -> Unit,
) {
    val context = LocalContext.current
    var adding by remember { mutableStateOf(false) }
    var cable by remember { mutableStateOf<CableHelp?>(null) }
    val bar = TopAppBarDefaults.pinnedScrollBehavior()
    Scaffold(
        modifier = Modifier.nestedScroll(bar.nestedScrollConnection),
        topBar = {
            CenterAlignedTopAppBar(
                title = { Wordmark() },
                actions = { IconButton(onClick = onSettings) { Icon(Icons.Rounded.Settings, "Settings") } },
                scrollBehavior = bar,
                colors = TopAppBarDefaults.centerAlignedTopAppBarColors(
                    containerColor = Color.Transparent,
                    scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer,
                ),
            )
        },
    ) { insets ->
        Column(
            Modifier
                .padding(insets)
                .verticalScroll(rememberScrollState())
                .padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            ModeCard(tick, mode, helper, actions)
            val issues = remember(tick, accessItems) { Health.issues(context) }
            val startHelper = { helper.starting = true; actions.getReady() }
            AttentionList(attention(
                context, mode, helper, issues, accessItems, onGrant,
                onStart = startHelper,
                onStopEverything = { helper.stopping = true; actions.stopEverything() },
                onCableHelp = { cable = it },
            ))
            UpdateCard(tick)
            QuickActions(helper, actions, startHelper)
            Computers(tick, onAdd = { adding = true })
            val apps = remember(tick) { Prefs.seenApps(context).size }
            Section("On your computers") {
                item {
                    ActionRow(Icons.Rounded.Notifications, "Notifications",
                              if (apps == 0) "Choose which ones" else if (apps == 1) "From 1 app" else "From $apps apps", onNotifications)
                }
                item { ShareCodesRow(tick) }
                item { AppsWhileLockedRow(tick) }
            }
        }
    }
    if (adding) Sheet("Add a computer", onDismiss = { adding = false }) {
        Section(color = MaterialTheme.colorScheme.surfaceContainerHighest) {
            item {
                ActionRow(Icons.Rounded.Cable, "With a cable", "Plug in, click Set Up on the computer",
                          onClick = { adding = false; cable = CableHelp.ADD })
            }
            item {
                ActionRow(Icons.Rounded.ContentCopy, "With a ticket", "Copy, then paste it on the computer",
                          onClick = { actions.copyTicket(); adding = false }, trailing = Icons.Rounded.ContentCopy)
            }
        }
    }
    cable?.let { CableSheet(it) { cable = null } }
}

/**
 * The wordmark from the README banner, cut out of it (white on transparent)
 * and tinted here, so it follows Material You and dark mode. An image rather
 * than a second font: it's a few KB, and it's those exact letters.
 */
@Composable
internal fun Wordmark() = Image(
    painterResource(R.drawable.bridge_wordmark),
    contentDescription = "Bridge",
    colorFilter = ColorFilter.tint(MaterialTheme.colorScheme.onSurface),
    modifier = Modifier.padding(vertical = 14.dp).height(18.dp).aspectRatio(1067f / 118f),
)

// MARK: - The mode card

/** How one of the three things Bridge does is going, seen from here. */
private enum class Working(val words: String) {
    YES("working"), ONE_WAY("from the computer only"), WAITING("waiting for a computer"), NO("off")
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ModeCard(tick: Int, mode: Mode, helper: HelperState, actions: Actions) {
    val context = LocalContext.current
    @Suppress("UNUSED_VARIABLE") val t = tick
    val mirroring = TunnelState.mirroring
    val scheme = MaterialTheme.colorScheme
    // Each mode has its own colour, so a glance at the card says which one it is.
    val container by animateColorAsState(
        if (mirroring) scheme.errorContainer else when (mode) {
            Mode.OFF -> scheme.surfaceContainerHigh
            Mode.NEARBY -> scheme.secondaryContainer
            Mode.ANYWHERE -> scheme.primaryContainer
        }, label = "mode",
    )
    val onContainer = if (mirroring) scheme.onErrorContainer else when (mode) {
        Mode.OFF -> scheme.onSurface
        Mode.NEARBY -> scheme.onSecondaryContainer
        Mode.ANYWHERE -> scheme.onPrimaryContainer
    }

    val linked = TunnelState.linkedComputers.isNotEmpty()
    val inTouch = linked || (TunnelState.tunnelOn && TunnelState.openStreams.get() > 0)
    val broken = Prefs.keyLost(context) || !Prefs.setupDone(context)
    val notifications = when {
        mode == Mode.OFF || !NotificationRelay.hasAccess(context) -> Working.NO
        inTouch || mirroring -> Working.YES
        else -> Working.WAITING
    }
    val clipboard = when {
        mode == Mode.OFF -> Working.NO
        mirroring -> Working.YES
        !inTouch -> Working.WAITING
        // Android lets only the helper read the clipboard in the background.
        helper.alive == false -> Working.ONE_WAY
        else -> Working.YES
    }
    val mirror = when {
        mirroring -> Working.YES
        mode == Mode.OFF || broken -> Working.NO
        linked || (TunnelState.tunnelOn && TunnelState.ready) -> Working.YES
        else -> Working.WAITING
    }

    Surface(shape = RoundedCornerShape(28.dp), color = container, contentColor = onContainer, modifier = Modifier.fillMaxWidth()) {
        val costs = mode == Mode.ANYWHERE && !mirroring
        // The note under the buttons sits in the middle of the space below them.
        Column(Modifier.padding(start = 24.dp, top = 24.dp, end = 24.dp, bottom = if (costs) 16.dp else 24.dp), verticalArrangement = Arrangement.spacedBy(18.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Icon(if (mirroring) Icons.Rounded.CastConnected else modeIcon(mode), null, Modifier.size(34.dp))
                Text(if (mirroring) "Mirroring" else modeName(mode), style = MaterialTheme.typography.displaySmall)
            }
            FlowRow(
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Tick("Notifications", notifications, container)
                Tick("Clipboard", clipboard, container)
                Tick("Mirroring", mirror, container)
            }
            if (mirroring) Button(
                onClick = actions.stopMirroring,
                shapes = ButtonDefaults.shapes(),
                colors = ButtonDefaults.buttonColors(containerColor = scheme.error, contentColor = scheme.onError),
                modifier = Modifier.fillMaxWidth().height(48.dp),
            ) { Text("Stop mirroring") }
            Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
                ModeButtons(mode, onContainer, actions.setMode)
                if (costs) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Icon(Icons.Outlined.Info, null, Modifier.size(16.dp))
                        Text("Anywhere uses data and more battery", style = MaterialTheme.typography.bodyMedium.copy(letterSpacing = 0.sp))
                    }
                }
            }
        }
    }
}

/** A tick and a word: ticked, a yellow arrow (one way), an empty ring (waiting) or a dash (off). */
@Composable
private fun Tick(name: String, state: Working, container: Color) {
    val plain = LocalContentColor.current
    val color = when (state) {
        Working.YES -> plain
        // Yellow only reads on a dark card; amber does the same job on a light one.
        Working.ONE_WAY -> if (container.luminance() < 0.4f) Color(0xFFFFD84D) else Color(0xFF7A5200)
        else -> plain.copy(alpha = 0.6f)
    }
    val icon = when (state) {
        Working.YES -> Icons.Rounded.CheckCircle
        Working.ONE_WAY -> Icons.AutoMirrored.Rounded.ArrowForward
        Working.WAITING -> Icons.Rounded.RadioButtonUnchecked
        Working.NO -> Icons.Rounded.RemoveCircle
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
        modifier = Modifier.clearAndSetSemantics { contentDescription = "$name, ${state.words}" },
    ) {
        Icon(icon, null, Modifier.size(18.dp), tint = color)
        Text(name, style = MaterialTheme.typography.bodyMedium, color = color, maxLines = 1)
    }
}

/** Off, Nearby, Anywhere: joined buttons, the chosen one rounder than the rest. */
@Composable
private fun ModeButtons(mode: Mode, onContainer: Color, onChange: (Mode) -> Unit) {
    // Shared by all three labels: shrinks a step whenever one doesn't fit.
    val fullSize = MaterialTheme.typography.labelLarge.fontSize
    var size by remember(fullSize) { mutableStateOf(fullSize) }
    Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        Mode.entries.forEachIndexed { i, m ->
            val selected = m == mode
            val outer = 22.dp
            val first by animateDpAsState(if (selected || i == 0) outer else 6.dp, label = "start")
            val last by animateDpAsState(if (selected || i == 2) outer else 6.dp, label = "end")
            Surface(
                shape = RoundedCornerShape(topStart = first, bottomStart = first, topEnd = last, bottomEnd = last),
                color = if (selected) MaterialTheme.colorScheme.surface else onContainer.copy(alpha = 0.12f),
                contentColor = if (selected) MaterialTheme.colorScheme.onSurface else onContainer,
                modifier = Modifier.weight(if (m == Mode.OFF) 0.7f else 1f),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                    modifier = Modifier
                        .selectable(selected, role = Role.RadioButton) { if (!selected) onChange(m) }
                        .height(44.dp)
                        .padding(horizontal = 8.dp),
                ) {
                    Icon(modeIcon(m), null, Modifier.size(16.dp))
                    FittedText(modeName(m), size) { if (size.value > 10f) size *= 0.92f }
                }
            }
        }
    }
}

/**
 * One line of text at [size]; [onOverflow] is told when it doesn't fit. In
 * Google Sans Flex, wider than Roboto, the icon plus "Anywhere" overflowed a
 * narrow card and lost its last letter. The buttons share one size, so all
 * three shrink together and the row stays even.
 */
@Composable
private fun FittedText(text: String, size: TextUnit, onOverflow: () -> Unit) {
    Text(
        text,
        style = MaterialTheme.typography.labelLarge.copy(fontSize = size),
        maxLines = 1,
        softWrap = false,
        onTextLayout = { if (it.hasVisualOverflow) onOverflow() },
    )
}

private fun modeName(mode: Mode) = when (mode) {
    Mode.OFF -> "Off"
    Mode.NEARBY -> "Nearby"
    Mode.ANYWHERE -> "Anywhere"
}

private fun modeIcon(mode: Mode): ImageVector = when (mode) {
    Mode.OFF -> Icons.Rounded.BluetoothDisabled
    Mode.NEARBY -> Icons.Rounded.Bluetooth
    Mode.ANYWHERE -> Icons.Rounded.Public
}

// MARK: - Quick actions

/** Get ready, Pause (for a banking app) and Turn off (USB debugging). */
@Composable
private fun QuickActions(helper: HelperState, actions: Actions, onStart: () -> Unit) {
    val context = LocalContext.current
    val pausedUntil = Prefs.pausedUntil(context)
    val paused = pausedUntil > System.currentTimeMillis()
    Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        QuickTile(0, if (helper.alive == true) "Ready" else "Get ready",
                  if (helper.alive == true) Icons.Rounded.CheckCircle else Icons.Rounded.PlayArrow,
                  "Starts the helper so a computer can connect", busy = helper.starting) {
            if (helper.alive != true) onStart()
        }
        if (paused) {
            val until = java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(pausedUntil))
            QuickTile(1, "Paused to $until", Icons.Rounded.PlayArrow, "Resumes now", onClick = actions.resume)
        } else {
            QuickTile(1, "Pause", Icons.Rounded.PauseCircle, "USB debugging off for 15 minutes, for banking apps", onClick = actions.pause)
        }
        QuickTile(2, "Turn off", Icons.Rounded.Lock, "Turns USB debugging off", busy = helper.stopping,
                  enabled = helper.usbDebugging || helper.alive == true || helper.stopping) {
            helper.stopping = true
            actions.turnDebuggingOff()
        }
    }
}

@Composable
private fun RowScope.QuickTile(
    i: Int, label: String, icon: ImageVector, hint: String,
    busy: Boolean = false, enabled: Boolean = true, onClick: () -> Unit,
) {
    val scheme = MaterialTheme.colorScheme
    Surface(shape = tileShape(i, 3, sideways = true), color = scheme.surfaceContainerHigh, modifier = Modifier.weight(1f)) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterVertically),
            modifier = Modifier
                .clickable(enabled = enabled && !busy, onClickLabel = hint, role = Role.Button, onClick = onClick)
                .heightIn(min = 76.dp)
                .padding(horizontal = 6.dp, vertical = 12.dp),
        ) {
            val dim = if (enabled) 1f else 0.4f
            if (busy) LoadingIndicator(Modifier.size(24.dp))
            else Icon(icon, null, Modifier.size(24.dp), tint = scheme.primary.copy(alpha = dim))
            Text(label, style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center, maxLines = 2,
                 color = scheme.onSurface.copy(alpha = dim))
        }
    }
}

// MARK: - Computers

/**
 * Every computer that has linked, by the name it gives itself, and when it was
 * last seen. No Forget: pairing lives on the computer, so forgetting happens there.
 */
@Composable
private fun Computers(tick: Int, onAdd: () -> Unit) {
    val context = LocalContext.current
    val linked = TunnelState.linkedComputers
    val mirroringTo = if (TunnelState.mirroring) TunnelState.sessionBy else ""
    val known = remember(tick) { Prefs.computers(context) }
    Section("Computers") {
        // Far away and mirroring, from a computer that has never linked nearby.
        if (mirroringTo.isNotEmpty() && known.none { it.name == mirroringTo }) item {
            ComputerRow(mirroringTo, "", "Mirroring now", here = true)
        }
        known.forEach { c ->
            item {
                val here = c.name in linked || c.name == mirroringTo
                ComputerRow(c.name, c.platform,
                            if (c.name == mirroringTo) "Mirroring now" else if (here) "Linked now" else "Last seen ${relative(c.lastSeen)}", here)
            }
        }
        item {
            BaseRow(Icons.Rounded.Add, "Add a computer", null, onClick = onAdd)
        }
    }
}

@Composable
internal fun ComputerRow(name: String, platform: String, detail: String, here: Boolean) = BaseRow(
    icon = if (platform == "mac" || platform.isEmpty()) Icons.Rounded.Laptop else Icons.Rounded.DesktopWindows,
    label = name, detail = detail,
    iconTint = if (here) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
) {
    if (here) Icon(Icons.Rounded.CheckCircle, null, Modifier.size(22.dp), tint = MaterialTheme.colorScheme.primary)
}
