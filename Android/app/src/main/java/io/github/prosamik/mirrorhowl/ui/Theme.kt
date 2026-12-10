package io.github.prosamik.mirrorhowl.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

// Colors from the wolf icon: deep slate night and brushed silver.
private val Light = lightColorScheme(
    primary = Color(0xFF2E3A50),
    onPrimary = Color.White,
    primaryContainer = Color(0xFFDCE3F0),
    onPrimaryContainer = Color(0xFF16202F),
    secondaryContainer = Color(0xFFE3E7EE),
    onSecondaryContainer = Color(0xFF1D2430),
    background = Color(0xFFF6F7F9),
    surface = Color(0xFFF6F7F9),
    surfaceContainer = Color(0xFFFFFFFF),
    surfaceContainerHigh = Color(0xFFEDEFF3),
    surfaceContainerHighest = Color(0xFFE5E8ED),
    onSurfaceVariant = Color(0xFF545C69),
    outlineVariant = Color(0xFFD4D8DF),
    error = Color(0xFFB3261E),
)

private val Dark = darkColorScheme(
    primary = Color(0xFFC3CDDE),
    onPrimary = Color(0xFF17202E),
    primaryContainer = Color(0xFF34405A),
    onPrimaryContainer = Color(0xFFDCE3F0),
    secondaryContainer = Color(0xFF2A3140),
    onSecondaryContainer = Color(0xFFDCE1EA),
    background = Color(0xFF0F1319),
    surface = Color(0xFF0F1319),
    surfaceContainer = Color(0xFF181D25),
    surfaceContainerHigh = Color(0xFF20262F),
    surfaceContainerHighest = Color(0xFF2A303A),
    onSurfaceVariant = Color(0xFFA9B1BE),
    outlineVariant = Color(0xFF2E3440),
    error = Color(0xFFF2B8B5),
)

@Composable
fun MirrorTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = if (isSystemInDarkTheme()) Dark else Light, content = content)
}
