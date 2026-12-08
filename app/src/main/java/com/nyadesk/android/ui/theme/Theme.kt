package com.nyadesk.android.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color

@Immutable
data class NyaDeskExtendedColors(
    val online: Color,
    val onlineContainer: Color,
    val warning: Color,
    val warningContainer: Color,
    val danger: Color,
    val dangerContainer: Color,
    val cardBorder: Color,
    val hudSurface: Color,
    val hudSurfaceElevated: Color,
    val hudBorder: Color,
    val hudOnSurface: Color,
    val hudOnSurfaceMuted: Color,
)

private val LightExtendedColors = NyaDeskExtendedColors(
    online = StatusOnlineLight,
    onlineContainer = StatusOnlineContainerLight,
    warning = StatusWarningLight,
    warningContainer = StatusWarningContainerLight,
    danger = StatusErrorLight,
    dangerContainer = StatusErrorContainerLight,
    cardBorder = LightOutlineVariant,
    hudSurface = HudSurface,
    hudSurfaceElevated = HudSurfaceElevated,
    hudBorder = HudBorder,
    hudOnSurface = HudOnSurface,
    hudOnSurfaceMuted = HudOnSurfaceMuted,
)

private val DarkExtendedColors = NyaDeskExtendedColors(
    online = StatusOnlineDark,
    onlineContainer = StatusOnlineContainerDark,
    warning = StatusWarningDark,
    warningContainer = StatusWarningContainerDark,
    danger = StatusErrorDark,
    dangerContainer = StatusErrorContainerDark,
    cardBorder = DarkOutlineVariant,
    hudSurface = HudSurface,
    hudSurfaceElevated = HudSurfaceElevated,
    hudBorder = HudBorder,
    hudOnSurface = HudOnSurface,
    hudOnSurfaceMuted = HudOnSurfaceMuted,
)

val LocalNyaDeskColors = staticCompositionLocalOf { LightExtendedColors }

private val NyaDeskLightColorScheme = lightColorScheme(
    primary = Color(0xFF2268C6),
    onPrimary = Color.White,
    primaryContainer = Color(0xFFDFECFF),
    onPrimaryContainer = NyaIndigo20,
    secondary = NyaMint40,
    onSecondary = Color.White,
    secondaryContainer = NyaMint90,
    onSecondaryContainer = NyaMint20,
    tertiary = NyaSakura40,
    onTertiary = Color.White,
    tertiaryContainer = NyaSakura90,
    onTertiaryContainer = NyaSakura20,
    background = LightBackground,
    onBackground = LightOnSurface,
    surface = LightSurface,
    onSurface = LightOnSurface,
    surfaceVariant = LightSurfaceVariant,
    onSurfaceVariant = LightOnSurfaceVariant,
    surfaceContainerLowest = Color.White,
    surfaceContainerLow = LightSurfaceContainerLow,
    surfaceContainer = LightSurfaceContainer,
    surfaceContainerHigh = LightSurfaceContainerHigh,
    surfaceContainerHighest = LightSurfaceVariant,
    outline = LightOutline,
    outlineVariant = LightOutlineVariant,
    error = StatusErrorLight,
    onError = Color.White,
    errorContainer = StatusErrorContainerLight,
    onErrorContainer = Color(0xFF7F1D1D),
)

private val NyaDeskDarkColorScheme = darkColorScheme(
    primary = NyaIndigo80,
    onPrimary = NyaIndigo20,
    primaryContainer = NyaIndigo30,
    onPrimaryContainer = NyaIndigo90,
    secondary = NyaMint80,
    onSecondary = NyaMint20,
    secondaryContainer = NyaMint30,
    onSecondaryContainer = NyaMint90,
    tertiary = NyaSakura80,
    onTertiary = NyaSakura20,
    tertiaryContainer = NyaSakura30,
    onTertiaryContainer = NyaSakura90,
    background = DarkBackground,
    onBackground = DarkOnSurface,
    surface = DarkSurface,
    onSurface = DarkOnSurface,
    surfaceVariant = DarkSurfaceVariant,
    onSurfaceVariant = DarkOnSurfaceVariant,
    surfaceContainerLowest = Color(0xFF0A0C14),
    surfaceContainerLow = DarkSurfaceContainerLow,
    surfaceContainer = DarkSurfaceContainer,
    surfaceContainerHigh = DarkSurfaceContainerHigh,
    surfaceContainerHighest = DarkSurfaceVariant,
    outline = DarkOutline,
    outlineVariant = DarkOutlineVariant,
    error = StatusErrorDark,
    onError = Color(0xFF450A0A),
    errorContainer = StatusErrorContainerDark,
    onErrorContainer = Color(0xFFFECACA),
)

object NyaDeskTheme {
    val extendedColors: NyaDeskExtendedColors
        @Composable
        get() = LocalNyaDeskColors.current
}

@Composable
fun NyaDeskTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val colorScheme = if (darkTheme) NyaDeskDarkColorScheme else NyaDeskLightColorScheme
    val extended = if (darkTheme) DarkExtendedColors else LightExtendedColors

    CompositionLocalProvider(LocalNyaDeskColors provides extended) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = NyaDeskTypography,
            shapes = NyaDeskShapes,
            content = content,
        )
    }
}
