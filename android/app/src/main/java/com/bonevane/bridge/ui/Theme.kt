package com.bonevane.bridge.ui

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import com.bonevane.bridge.R
import androidx.compose.ui.unit.sp

/**
 * Material 3 with Material You: on Android 12+ the palette is derived from the
 * user's wallpaper, so Bridge looks like it belongs to the phone rather than
 * bringing its own brand colours. Older versions fall back to a fixed scheme.
 */
private val FallbackLight = lightColorScheme(
    primary = Color(0xFF00658E),
    secondary = Color(0xFF4E616D),
    tertiary = Color(0xFF615A7C),
)

private val FallbackDark = darkColorScheme(
    primary = Color(0xFF83CFFF),
    secondary = Color(0xFFB5C9D7),
    tertiary = Color(0xFFCBC1E9),
)

/**
 * Google Sans Flex, bundled (res/font, SIL Open Font License; the licence ships
 * in assets/licenses): the typeface Material 3 Expressive is designed around.
 * Without it the app got the phone's default, Roboto on a Pixel.
 *
 * It's one *variable* font file. Compose needs one entry per weight it should
 * pick, each pinning the file's weight axis to that weight, or every weight
 * would render as the font's default (Regular).
 */
@OptIn(ExperimentalTextApi::class)
private val GoogleSansFlex = FontFamily(
    listOf(FontWeight.Normal, FontWeight.Medium, FontWeight.SemiBold, FontWeight.Bold).map { weight ->
        Font(
            R.font.google_sans_flex,
            weight = weight,
            variationSettings = FontVariation.Settings(FontVariation.weight(weight.weight)),
        )
    }
)

/**
 * "Expressive" typography: the headline sizes are pushed up and the weights made
 * heavier than the defaults, which is what gives Material 3 Expressive its
 * confident, large-type feel. Every style is in Google Sans Flex.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
private val ExpressiveType = Typography().run {
    copy(
        displayLarge = displayLarge.copy(fontFamily = GoogleSansFlex),
        displayMedium = displayMedium.copy(fontFamily = GoogleSansFlex),
        displaySmall = displaySmall.copy(fontFamily = GoogleSansFlex, fontWeight = FontWeight.Bold),
        headlineLarge = headlineLarge.copy(fontFamily = GoogleSansFlex, fontWeight = FontWeight.Bold),
        headlineMedium = headlineMedium.copy(fontFamily = GoogleSansFlex, fontWeight = FontWeight.SemiBold),
        headlineSmall = headlineSmall.copy(fontFamily = GoogleSansFlex, fontWeight = FontWeight.SemiBold),
        titleLarge = titleLarge.copy(fontFamily = GoogleSansFlex, fontWeight = FontWeight.Bold),
        titleMedium = titleMedium.copy(fontFamily = GoogleSansFlex, fontWeight = FontWeight.SemiBold),
        titleSmall = titleSmall.copy(fontFamily = GoogleSansFlex),
        bodyLarge = bodyLarge.copy(fontFamily = GoogleSansFlex),
        bodyMedium = bodyMedium.copy(fontFamily = GoogleSansFlex),
        bodySmall = bodySmall.copy(fontFamily = GoogleSansFlex),
        labelLarge = TextStyle(fontFamily = GoogleSansFlex, fontWeight = FontWeight.SemiBold, fontSize = 15.sp),
        labelMedium = labelMedium.copy(fontFamily = GoogleSansFlex),
        labelSmall = labelSmall.copy(fontFamily = GoogleSansFlex),
        // Expressive's heavier variants (the problem and update cards use them).
        displayLargeEmphasized = displayLargeEmphasized.copy(fontFamily = GoogleSansFlex),
        displayMediumEmphasized = displayMediumEmphasized.copy(fontFamily = GoogleSansFlex),
        displaySmallEmphasized = displaySmallEmphasized.copy(fontFamily = GoogleSansFlex),
        headlineLargeEmphasized = headlineLargeEmphasized.copy(fontFamily = GoogleSansFlex),
        headlineMediumEmphasized = headlineMediumEmphasized.copy(fontFamily = GoogleSansFlex),
        headlineSmallEmphasized = headlineSmallEmphasized.copy(fontFamily = GoogleSansFlex),
        titleLargeEmphasized = titleLargeEmphasized.copy(fontFamily = GoogleSansFlex),
        titleMediumEmphasized = titleMediumEmphasized.copy(fontFamily = GoogleSansFlex),
        titleSmallEmphasized = titleSmallEmphasized.copy(fontFamily = GoogleSansFlex),
        bodyLargeEmphasized = bodyLargeEmphasized.copy(fontFamily = GoogleSansFlex),
        bodyMediumEmphasized = bodyMediumEmphasized.copy(fontFamily = GoogleSansFlex),
        bodySmallEmphasized = bodySmallEmphasized.copy(fontFamily = GoogleSansFlex),
        labelLargeEmphasized = labelLargeEmphasized.copy(fontFamily = GoogleSansFlex),
        labelMediumEmphasized = labelMediumEmphasized.copy(fontFamily = GoogleSansFlex),
        labelSmallEmphasized = labelSmallEmphasized.copy(fontFamily = GoogleSansFlex),
    )
}

@Composable
fun BridgeTheme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val context = LocalContext.current
    val colors = when {
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ->
            if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        dark -> FallbackDark
        else -> FallbackLight
    }
    MaterialTheme(colorScheme = colors, typography = ExpressiveType, content = content)
}
