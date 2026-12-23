@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class,
            androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package com.bonevane.bridge.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ArrowBack
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

// The pieces every screen is built from: rows, groups of rows, an icon on a
// Material shape, and the frame of a page you go into and back out of.

private val BIG = 24.dp
private val SMALL = 6.dp

/**
 * The shape of tile [i] of [count] in a group: large outer corners, small ones
 * between tiles, so the 2 dp gap reads as a seam rather than as separate cards.
 */
internal fun tileShape(i: Int, count: Int, sideways: Boolean = false): Shape {
    val first = if (i == 0) BIG else SMALL
    val last = if (i == count - 1) BIG else SMALL
    return if (sideways) RoundedCornerShape(topStart = first, bottomStart = first, topEnd = last, bottomEnd = last)
    else RoundedCornerShape(topStart = first, topEnd = first, bottomStart = last, bottomEnd = last)
}

/** Collects a section's rows so [Section] can shape each one by its position. */
class SectionScope {
    val items = mutableListOf<@Composable () -> Unit>()
    fun item(content: @Composable () -> Unit) { items.add(content) }
}

/** A group of rows, each its own tile, under a title in the accent colour. */
@Composable
internal fun Section(
    title: String? = null,
    color: Color = MaterialTheme.colorScheme.surfaceContainer,
    content: SectionScope.() -> Unit,
) {
    val rows = SectionScope().apply(content).items
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        if (title != null) Text(
            title,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.primary,
            modifier = Modifier.padding(start = 12.dp, bottom = 6.dp),
        )
        rows.forEachIndexed { i, row ->
            Surface(shape = tileShape(i, rows.size), color = color, modifier = Modifier.fillMaxWidth()) { row() }
        }
    }
}

/** One row: icon, title, a short line under it, and whatever goes at the end. */
@Composable
internal fun BaseRow(
    icon: ImageVector?,
    label: String,
    detail: String?,
    onClick: (() -> Unit)? = null,
    iconTint: Color = MaterialTheme.colorScheme.primary,
    end: @Composable () -> Unit = {},
) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .heightIn(min = 60.dp)
            .padding(start = 20.dp, end = 18.dp, top = 12.dp, bottom = 12.dp),
    ) {
        if (icon != null) {
            Icon(icon, null, tint = iconTint, modifier = Modifier.size(22.dp))
            Spacer(Modifier.width(16.dp))
        }
        Column(Modifier.weight(1f)) {
            Text(label, style = MaterialTheme.typography.bodyLarge)
            if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall,
                                     color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Spacer(Modifier.width(12.dp))
        end()
    }
}

@Composable
internal fun SwitchRow(
    icon: ImageVector?,
    label: String,
    detail: String?,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) = BaseRow(icon, label, detail, onClick = { onCheckedChange(!checked) }) {
    Switch(checked = checked, onCheckedChange = onCheckedChange)
}

@Composable
internal fun ActionRow(
    icon: ImageVector?,
    label: String,
    detail: String?,
    onClick: () -> Unit,
    trailing: ImageVector = Icons.Rounded.ChevronRight,
) = BaseRow(icon, label, detail, onClick) {
    Icon(trailing, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
}

/** An icon on one of Material 3 Expressive's shapes (cookie, burst…). */
@Composable
internal fun ShapeBadge(
    polygon: androidx.graphics.shapes.RoundedPolygon,
    icon: ImageVector,
    container: Color,
    content: Color,
    size: Dp = 48.dp,
) {
    Box(
        Modifier.size(size).clip(polygon.toShape()).background(container),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, null, tint = content, modifier = Modifier.size(size * 0.5f))
    }
}

/** A numbered list of things to do, for the sheets. */
@Composable
internal fun Steps(vararg steps: Pair<String, String>) {
    Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
        steps.forEachIndexed { i, (title, detail) ->
            Row {
                Text("${i + 1}", style = MaterialTheme.typography.titleLarge,
                     color = MaterialTheme.colorScheme.primary, modifier = Modifier.width(32.dp))
                Column {
                    Text(title, style = MaterialTheme.typography.bodyLarge)
                    Text(detail, style = MaterialTheme.typography.bodySmall,
                         color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}

/** A page reached from the home screen: back arrow, title, scrolling content. */
@Composable
internal fun Page(
    title: String,
    onBack: () -> Unit,
    actions: @Composable () -> Unit = {},
    content: @Composable ColumnScope.() -> Unit,
) {
    val bar = TopAppBarDefaults.pinnedScrollBehavior()
    Scaffold(
        modifier = Modifier.nestedScroll(bar.nestedScrollConnection),
        topBar = {
            TopAppBar(
                title = { Text(title, style = MaterialTheme.typography.titleLarge) },
                navigationIcon = {
                    @Suppress("DEPRECATION")
                    IconButton(onClick = onBack) { Icon(Icons.Rounded.ArrowBack, "Back") }
                },
                actions = { actions() },
                scrollBehavior = bar,
                colors = TopAppBarDefaults.topAppBarColors(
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
            content = content,
        )
    }
}
