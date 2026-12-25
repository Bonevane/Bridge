@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class,
            androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package com.bonevane.bridge.ui

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Bluetooth
import androidx.compose.material.icons.rounded.BluetoothDisabled
import androidx.compose.material.icons.rounded.Cable
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Laptop
import androidx.compose.material.icons.rounded.RadioButtonUnchecked
import androidx.compose.material.icons.rounded.Smartphone
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.bonevane.bridge.Access
import com.bonevane.bridge.AdbToggle
import com.bonevane.bridge.Brand
import com.bonevane.bridge.Prefs
import com.bonevane.bridge.TunnelState
import com.bonevane.bridge.bluetoothIsOn
import com.bonevane.bridge.turnOnBluetooth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * The first run: allow, plug in once, done. It never blocks. Some phones don't
 * report a permission they've granted, so Next always works and only asks
 * "Continue without these?" when something looks missing.
 */
@Composable
internal fun SetupScreen(tick: Int, accessItems: List<Access>, onGrant: (Access) -> Unit, onCopyTicket: () -> Unit, onDone: () -> Unit) {
    val context = LocalContext.current
    var step by rememberSaveable { mutableIntStateOf(1) }
    var asking by remember { mutableStateOf(false) }
    var noCable by remember { mutableStateOf(false) }
    // Only Xiaomi says whether its background switch is on; elsewhere, having been there will do.
    val missing = accessItems.filter { !it.granted && !(it.id == "autostart" && !Access.isXiaomi() && Prefs.accessOpened(context, it.id)) }
    val cable = rememberCable(tick)
    BackHandler(enabled = step > 1) { step-- }
    // Set up from the computer: nothing left to do here.
    LaunchedEffect(step, cable.trusted) { if (step == 2 && cable.trusted) step = 3 }
    // Paired with a ticket instead, and linked.
    val linked = TunnelState.linkedComputers.isNotEmpty()
    LaunchedEffect(tick, linked) { if (step == 2 && linked && !cable.started) step = 3 }

    Scaffold(topBar = { CenterAlignedTopAppBar(title = { Wordmark() }) }) { insets ->
        Column(Modifier.padding(insets).fillMaxSize().padding(horizontal = 24.dp)) {
            val progress by animateFloatAsState(step / 3f, MaterialTheme.motionScheme.slowSpatialSpec(), label = "progress")
            LinearWavyProgressIndicator(progress = { progress }, amplitude = { 1f },
                                        modifier = Modifier.fillMaxWidth().padding(top = 8.dp, bottom = 28.dp))
            Column(Modifier.weight(1f).verticalScroll(rememberScrollState())) {
                when (step) {
                    1 -> {
                        Heading("Let Bridge in", "Allow what you can. You can always continue.")
                        Section { accessItems.forEach { access -> item { AccessRow(access, tick, onGrant) } } }
                    }
                    2 -> PlugIn(cable)
                    else -> Finished(tick, cable, accessItems, onGrant)
                }
                Spacer(Modifier.height(16.dp))
            }
            when (step) {
                1 -> Big("Next") { if (missing.isEmpty()) step = 2 else asking = true }
                2 -> {
                    Big("Waiting for your computer", enabled = false) {}
                    Row(Modifier.fillMaxWidth().padding(bottom = 8.dp), horizontalArrangement = Arrangement.SpaceEvenly) {
                        TextButton(onClick = { noCable = true }) { Text("No cable?") }
                        TextButton(onClick = onDone) { Text("Skip for now") }
                    }
                }
                else -> Big("Done", onClick = onDone)
            }
        }
    }

    if (noCable) Sheet("Without a cable", onDismiss = { noCable = false }) {
        Text("Notifications work, and copying from the computer to this phone. Mirroring needs the cable once.",
             style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Section(color = MaterialTheme.colorScheme.surfaceContainerHighest) {
            item {
                ActionRow(Icons.Rounded.ContentCopy, "Copy a ticket", "Send it to your computer and paste it in Bridge there",
                          onClick = { onCopyTicket(); noCable = false }, trailing = Icons.Rounded.ContentCopy)
            }
        }
    }
    if (asking) AlertDialog(
        onDismissRequest = { asking = false },
        title = { Text(if (missing.size == 1) "Continue without this?" else "Continue without these?") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
                missing.forEach { access ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(accessIcon(access.id), null, tint = MaterialTheme.colorScheme.primary)
                        Spacer(Modifier.width(16.dp))
                        Column {
                            Text(access.name, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurface)
                            Text(access.without, style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            }
        },
        confirmButton = { Button(onClick = { asking = false }, shapes = ButtonDefaults.shapes()) { Text("Go back") } },
        dismissButton = { TextButton(onClick = { asking = false; step = 2 }) { Text("Continue anyway") } },
    )
}

@Composable
private fun Heading(title: String, detail: String) {
    Text(title, style = MaterialTheme.typography.headlineMedium)
    Text(detail, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant,
         modifier = Modifier.padding(top = 6.dp, bottom = 24.dp))
}

@Composable
private fun Big(label: String, enabled: Boolean = true, onClick: () -> Unit) = Button(
    onClick = onClick, enabled = enabled, shapes = ButtonDefaults.shapes(),
    modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp).height(56.dp),
) { Text(label, style = MaterialTheme.typography.titleMedium) }

// MARK: - Plug in, just this once

/** How far the one visit to the cable has come. */
private class Cable {
    var debugging by mutableStateOf(false)
    var plugged by mutableStateOf(false)
    var started by mutableStateOf(false)
    var trusted by mutableStateOf(false)
    var bluetooth by mutableStateOf(true)
    /** The maker's second switch for USB debugging (see [Brand.debuggingStep]). */
    var security by mutableStateOf(false)
}

@Composable
private fun rememberCable(tick: Int): Cable {
    val context = LocalContext.current
    val cable = remember { Cable() }
    LaunchedEffect(tick) {
        while (true) {
            cable.debugging = withContext(Dispatchers.IO) { AdbToggle.isEnabled(context) }
            if (Brand.current.debuggingStep != null) cable.security = withContext(Dispatchers.IO) { AdbToggle.secondSwitchOn(context) }
            cable.plugged = usbConnected(context)
            cable.bluetooth = bluetoothIsOn(context)
            cable.started = Prefs.shellArmedUntil(context) > System.currentTimeMillis() || Prefs.setupDone(context)
            cable.trusted = Prefs.setupDone(context) && Prefs.adbKeyAuthorized(context) && !Prefs.keyLost(context)
            delay(1_000)
        }
    }
    return cable
}

/** Android keeps the last USB state around for whoever asks. */
private fun usbConnected(context: Context): Boolean = runCatching {
    context.registerReceiver(null, IntentFilter("android.hardware.usb.action.USB_STATE"))
        ?.getBooleanExtra("connected", false) == true
}.getOrDefault(false)

private fun openDeveloperOptions(context: Context) {
    // Xiaomi, or a phone without Developer options yet: its own settings are the next best place.
    runCatching { context.startActivity(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)) }
        .recoverCatching { context.startActivity(Intent(Settings.ACTION_DEVICE_INFO_SETTINGS)) }
}

@Composable
private fun ColumnScope.PlugIn(cable: Cable) {
    val context = LocalContext.current
    Heading("Plug in, just this once", "After this, everything is wireless.")
    Devices(Icons.Rounded.Cable)
    Todo(cable.bluetooth, if (cable.bluetooth) "Bluetooth on" else "Turn on Bluetooth", "It links this phone to your computer") {
        turnOnBluetooth(context)
    }
    Todo(cable.debugging, if (cable.debugging) "USB debugging on" else "Turn on USB debugging",
         if (Brand.current == Brand.SAMSUNG) "In Developer options. If it's greyed out, turn off Auto Blocker first"
         else "In Developer options. If you don't have them: Settings, About phone, tap Build number 7 times") { openDeveloperOptions(context) }
    Brand.current.debuggingStep?.let { (what, where) ->
        Todo(cable.security, if (cable.security && Access.isXiaomi()) "USB debugging (Security settings) on" else what, where) { openDeveloperOptions(context) }
    }
    Todo(cable.plugged, if (cable.plugged) "Cable connected" else "Connect the cable", null, null)
    Todo(cable.started, "Continue on your computer", "In Bridge there", null)
    Todo(cable.trusted, "Tap Allow when Android asks", when (TunnelState.keyAsk) {
        "again" -> "It was allowed only once. Again, and tick “Always allow from this computer”"
        "once" -> "It was allowed only once. Set up again on the computer, and tick “Always allow”"
        "refused" -> "It wasn't allowed. Try again on the computer"
        else -> "Tick “Always allow from this computer” too"
    }, null)
}

@Composable
private fun Todo(done: Boolean, title: String, detail: String?, onOpen: (() -> Unit)?) {
    val scheme = MaterialTheme.colorScheme
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().padding(vertical = 10.dp)) {
        Icon(if (done) Icons.Rounded.CheckCircle else Icons.Rounded.RadioButtonUnchecked, if (done) "Done" else "To do",
             tint = scheme.primary)
        Spacer(Modifier.width(16.dp))
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, color = if (done) scheme.onSurfaceVariant else scheme.onSurface)
            if (!done && detail != null) Text(detail, style = MaterialTheme.typography.bodySmall, color = scheme.onSurfaceVariant)
        }
        if (!done && onOpen != null) TextButton(onClick = onOpen) { Text("Open") }
    }
}

/** The phone and a computer, and what joins them. */
@Composable
private fun Devices(joinedBy: ImageVector) {
    val scheme = MaterialTheme.colorScheme
    Row(
        horizontalArrangement = Arrangement.spacedBy(18.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.fillMaxWidth().padding(top = 12.dp, bottom = 28.dp),
    ) {
        Icon(Icons.Rounded.Smartphone, null, Modifier.size(88.dp), tint = scheme.onSurface)
        Icon(joinedBy, null, Modifier.size(40.dp), tint = scheme.primary)
        Icon(Icons.Rounded.Laptop, null, Modifier.size(112.dp), tint = scheme.onSurface)
    }
}

// MARK: - Done

@Composable
private fun ColumnScope.Finished(tick: Int, cable: Cable, accessItems: List<Access>, onGrant: (Access) -> Unit) {
    @Suppress("UNUSED_VARIABLE") val t = tick
    if (cable.trusted) Heading("You can unplug now", "Click Mirror Phone on your computer to try it.")
    else Heading("You're linked", "Plug in once, later, to mirror this phone too.")
    Devices(Icons.Rounded.Bluetooth)
    val linked = TunnelState.linkedComputers
    Section {
        // What stands in the way of the link, if this phone knows of something.
        val denied = accessItems.firstOrNull { it.id == "nearby" && !it.granted }
        if (linked.isEmpty()) item {
            when {
                denied != null -> ActionRow(Icons.Rounded.BluetoothDisabled, "Bluetooth isn't allowed yet", denied.without, onClick = { onGrant(denied) })
                !cable.bluetooth -> {
                    val context = LocalContext.current
                    ActionRow(Icons.Rounded.BluetoothDisabled, "Bluetooth is off", "Turn it on to link your computer", onClick = {
                        turnOnBluetooth(context)
                    })
                }
                else -> BaseRow(Icons.Rounded.Laptop, "Linking to your computer", "Turn on Bluetooth there too. If it asks to pair, accept")
            }
        }
        linked.forEach { name ->
            item {
                BaseRow(Icons.Rounded.Laptop, name, null) {
                    Text("Linked", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.primary)
                }
            }
        }
    }
}
