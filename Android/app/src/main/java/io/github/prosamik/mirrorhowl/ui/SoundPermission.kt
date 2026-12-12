package io.github.prosamik.mirrorhowl.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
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
import androidx.core.content.ContextCompat

/**
 * The phone's sound on the Mac (played live while sharing, and in recordings): Android captures other apps' sound only
 * with the microphone permission (nothing is recorded from the microphone itself). Shown until it is allowed; the
 * person decides, nothing asks on its own. The Mac asks for sound again by itself once it is allowed.
 */
@Composable
fun SoundForRecordings() {
    val context = LocalContext.current
    var allowed by remember {
        mutableStateOf(ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
    }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed = it }
    if (allowed) {
        Text("While you share the screen, the Mac plays this phone's sound and can record it, from apps that allow it.",
             style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    } else {
        Text("To hear this phone's sound on the Mac, allow sound. Android asks for the microphone to capture other apps' sound; nothing is recorded from the microphone, and only apps that allow capture are heard.",
             style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        OutlinedButton(onClick = { ask.launch(Manifest.permission.RECORD_AUDIO) }, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            OneLine("Allow Sound")
        }
    }
}
