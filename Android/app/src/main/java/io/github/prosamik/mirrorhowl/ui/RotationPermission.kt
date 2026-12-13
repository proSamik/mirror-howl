package io.github.prosamik.mirrorhowl.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleResumeEffect
import io.github.prosamik.mirrorhowl.service.Rotator

/**
 * Rotate from the Mac: Android lets an app turn the screen only through "Modify system settings", which the person
 * allows once in Settings. Shown until it is allowed; checked again each time the app comes back to the front.
 */
@Composable
fun RotationFromTheMac() {
    val context = LocalContext.current
    var allowed by remember { mutableStateOf(Rotator.allowed(context)) }
    LifecycleResumeEffect(Unit) {
        allowed = Rotator.allowed(context)
        onPauseOrDispose {}
    }
    if (allowed) {
        Text("Your Mac can rotate this phone's screen.",
             style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    } else {
        Text("To rotate this phone from the Mac, allow Mirror Howl to modify system settings. It only turns auto-rotate off while the Mac holds the screen sideways, and turns it back on in portrait.",
             style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        OutlinedButton(onClick = { Rotator.openPermission(context) }, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            OneLine("Allow Rotation")
        }
    }
}
