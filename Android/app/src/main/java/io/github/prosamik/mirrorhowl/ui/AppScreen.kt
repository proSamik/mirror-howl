package io.github.prosamik.mirrorhowl.ui

import android.net.Uri
import android.os.Build
import android.text.format.DateUtils
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.InlineTextContent
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.appendInlineContent
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.InsertDriveFile
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Laptop
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import io.github.prosamik.mirrorhowl.R
import io.github.prosamik.mirrorhowl.net.DiscoveredMac
import io.github.prosamik.mirrorhowl.service.EngineState
import io.github.prosamik.mirrorhowl.service.MirrorEngine
import io.github.prosamik.mirrorhowl.service.ReceivedItem
import java.net.InetSocketAddress

/** What the screen asks the activity to do (system screens and other apps). */
interface AppActions {
    fun openAccessibilitySettings()
    fun openAppInfo()
    fun open(uri: Uri, mimeType: String?)
    fun share(uri: Uri, mimeType: String?)
}

@Composable
fun AppScreen(actions: AppActions) {
    val state by MirrorEngine.state.collectAsState()
    Surface(color = MaterialTheme.colorScheme.background, modifier = Modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing)) {
            // Tablets and landscape phones: two columns; phones in portrait: one.
            val wide = maxWidth >= 720.dp
            Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Column(Modifier.widthIn(max = if (wide) 1100.dp else 640.dp).fillMaxWidth()) {
                    Header()
                    if (wide) {
                        Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(12.dp)) { LeftColumn(state, actions) }
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(12.dp)) { RightColumn(state, actions) }
                        }
                    } else {
                        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            LeftColumn(state, actions)
                            RightColumn(state, actions)
                        }
                    }
                    Footer()
                }
            }
        }
    }
}

@Composable
private fun ColumnScope.LeftColumn(state: EngineState, actions: AppActions) {
    MacCard(state)
    if (state.paired) {
        ScreenCard(state)
        ControlCard(state, actions)
    }
}

@Composable
private fun ColumnScope.RightColumn(state: EngineState, actions: AppActions) {
    if (state.paired) {
        CameraCard(state)
        FilesCard(state, actions)
    }
}

@Composable
private fun Header() {
    Row(Modifier.fillMaxWidth().padding(top = 12.dp, bottom = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Image(
            painterResource(R.drawable.wolf_icon), contentDescription = null,
            modifier = Modifier.size(30.dp).clip(RoundedCornerShape(7.dp)),
        )
        Spacer(Modifier.size(12.dp))
        Text("Mirror Howl", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun Footer() {
    Row(
        Modifier.fillMaxWidth().padding(vertical = 20.dp),
        horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Outlined.Lock, null, Modifier.size(14.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.size(6.dp))
        Text("Everything stays on your local network", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun Section(title: String? = null, trailing: @Composable (() -> Unit)? = null, content: @Composable ColumnScope.() -> Unit) {
    Surface(color = MaterialTheme.colorScheme.surfaceContainer, shape = RoundedCornerShape(20.dp), modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            if (title != null) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                    trailing?.invoke()
                }
            }
            content()
        }
    }
}

@Composable
private fun Hint(text: String) =
    Text(text, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)

// MARK: Mac

@Composable
private fun MacCard(state: EngineState) {
    if (!state.paired) { PairCard(state); return }
    var confirmForget by remember { mutableStateOf(false) }
    Section {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Outlined.Laptop, null, Modifier.size(28.dp), tint = MaterialTheme.colorScheme.primary)
            Spacer(Modifier.size(12.dp))
            Column(Modifier.weight(1f)) {
                Text(state.macName ?: "Your Mac", style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(8.dp).clip(CircleShape).background(if (state.connected) Color(0xFF34A853) else Color(0xFFF2A600)))
                    Spacer(Modifier.size(6.dp))
                    Text(state.status, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            IconButton(onClick = { confirmForget = true }) {
                Icon(Icons.Outlined.Delete, "Forget this Mac", tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        state.message?.let { Message(it) }
    }
    if (confirmForget) {
        AlertDialog(
            onDismissRequest = { confirmForget = false },
            title = { Text("Forget ${state.macName ?: "this Mac"}?") },
            text = { Text("To connect again, pair with a new code from the Mac.") },
            confirmButton = { TextButton(onClick = { confirmForget = false; MirrorEngine.forgetMac() }) { Text("Forget") } },
            dismissButton = { TextButton(onClick = { confirmForget = false }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun Message(text: String) {
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(MaterialTheme.colorScheme.secondaryContainer).padding(start = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(text, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f).padding(vertical = 10.dp))
        IconButton(onClick = { MirrorEngine.dismissMessage() }) { Icon(Icons.Outlined.Close, "Dismiss") }
    }
}

@Composable
private fun PairCard(state: EngineState) {
    val macs by MirrorEngine.finder.macs.collectAsState()
    val finderError by MirrorEngine.finder.error.collectAsState()
    var target by remember { mutableStateOf<DiscoveredMac?>(null) }
    var manual by rememberSaveable { mutableStateOf(false) }
    var address by rememberSaveable { mutableStateOf("") }
    Section("Pair with your Mac") {
        Hint("On the Mac, open Mirror Howl and click Pair New Device. Then pick the Mac here and type the code it shows.")
        if (macs.isEmpty()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                Spacer(Modifier.size(10.dp))
                Hint(finderError ?: "Looking for Macs on this Wi-Fi")
            }
        }
        macs.forEach { mac ->
            Row(
                Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable { MirrorEngine.clearPairingError(); target = mac }
                    .background(MaterialTheme.colorScheme.surfaceContainerHigh).padding(12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(Icons.Outlined.Laptop, null, tint = MaterialTheme.colorScheme.primary)
                Spacer(Modifier.size(12.dp))
                Text(mac.name, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text("Pair", color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.Medium)
            }
        }
        if (!manual) {
            TextButton(onClick = { manual = true }, contentPadding = ButtonDefaults.TextButtonContentPadding) { Text("Enter the Mac's address instead") }
        } else {
            Row(verticalAlignment = Alignment.CenterVertically) {
                OutlinedTextField(
                    address, { address = it.trim() }, Modifier.weight(1f), singleLine = true,
                    label = { Text("Address and port") }, placeholder = { Text("192.168.1.20:52814") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                )
                Spacer(Modifier.size(8.dp))
                val parsed = parseAddress(address)
                Button(enabled = parsed != null, onClick = { target = DiscoveredMac(parsed!!.hostString, parsed) }) { Text("Pair") }
            }
        }
    }
    target?.let { mac -> CodeDialog(mac, state) { target = null } }
}

/** "host:port" typed by the person. */
private fun parseAddress(text: String): InetSocketAddress? {
    val host = text.substringBeforeLast(':', "").removePrefix("[").removeSuffix("]")
    val port = text.substringAfterLast(':', "").toIntOrNull() ?: return null
    if (host.isEmpty() || port !in 1..65535) return null
    return InetSocketAddress.createUnresolved(host, port)
}

@Composable
private fun CodeDialog(mac: DiscoveredMac, state: EngineState, close: () -> Unit) {
    var code by rememberSaveable { mutableStateOf("") }
    // Paired: the dialog's job is done.
    if (state.paired) { close(); return }
    AlertDialog(
        onDismissRequest = close,
        title = { Text("Pair with ${mac.name}") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("Type the 6-digit code shown on the Mac.")
                OutlinedTextField(
                    code,
                    { v -> code = v.filter(Char::isDigit).take(6); if (code.length == 6 && !state.pairing) MirrorEngine.pair(mac, code) },
                    singleLine = true, label = { Text("Code") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                    textStyle = MaterialTheme.typography.headlineSmall.copy(letterSpacing = MaterialTheme.typography.headlineSmall.letterSpacing * 2),
                )
                if (state.pairing) Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp); Spacer(Modifier.size(8.dp)); Text("Pairing")
                }
                state.pairingError?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = {
            TextButton(enabled = code.length == 6 && !state.pairing, onClick = { MirrorEngine.pair(mac, code) }) { Text("Pair") }
        },
        dismissButton = { TextButton(onClick = close) { Text("Cancel") } },
    )
}

// MARK: Screen

@Composable
private fun ScreenCard(state: EngineState) {
    Section("Screen") {
        Hint(
            when {
                state.sharing -> "Your Mac shows this screen" + (state.transport?.let { " (video over $it)" } ?: "") + "."
                else -> "Show this phone on your Mac. Android asks for permission every time sharing starts."
            }
        )
        if (state.sharing) {
            FilledTonalButton(onClick = { MirrorEngine.stopSharing() }, modifier = Modifier.fillMaxWidth().height(48.dp)) { Text("Stop Sharing") }
        } else {
            Button(
                onClick = { MirrorEngine.requestSharing(fromMac = false) }, enabled = state.connected && !state.sharingStarting,
                modifier = Modifier.fillMaxWidth().height(48.dp),
            ) { Text("Start Sharing") }
        }
    }
}

// MARK: Control

@Composable
private fun ControlCard(state: EngineState, actions: AppActions) {
    Section("Control from the Mac") {
        if (state.control) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.CheckCircle, null, tint = Color(0xFF34A853))
                Spacer(Modifier.size(8.dp))
                Hint("On. Your Mac can tap, swipe and type here, and start sharing by itself.")
            }
        } else {
            Hint("Let the Mac tap, swipe and type on this phone, and start sharing without you touching it. Turn it on once:")
            Step(1, "Tap Turn On, then switch on {icon} Mirror Howl.")
            if (Build.VERSION.SDK_INT >= 33) {
                Step(2, "If Android says the setting is restricted, tap App Info, open the menu at the top right, choose Allow restricted settings, then try again.")
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = actions::openAccessibilitySettings) { Text("Turn On") }
                if (Build.VERSION.SDK_INT >= 33) OutlinedButton(onClick = actions::openAppInfo) { Text("App Info") }
            }
        }
    }
}

/** A numbered step. `{icon}` in [text] shows the app icon inline, centred on the line, so the person knows what to look for. */
@Composable
private fun Step(n: Int, text: String) {
    Row {
        Text("$n.", style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.SemiBold, modifier = Modifier.widthIn(min = 22.dp))
        val annotated = buildAnnotatedString {
            text.split("{icon}").forEachIndexed { i, part -> if (i > 0) appendInlineContent(INLINE_ICON, "[icon]"); append(part) }
        }
        val icon = InlineTextContent(Placeholder(1.25.em, 1.25.em, PlaceholderVerticalAlign.TextCenter)) {
            Image(painterResource(R.drawable.wolf_icon), null, Modifier.fillMaxSize().clip(RoundedCornerShape(22)))
        }
        Text(annotated, style = MaterialTheme.typography.bodyLarge, inlineContent = mapOf(INLINE_ICON to icon))
    }
}

private const val INLINE_ICON = "appIcon"

// MARK: Camera

@Composable
private fun CameraCard(state: EngineState) {
    Section("Camera", trailing = {
        Switch(checked = state.cameraOn, enabled = state.connected, onCheckedChange = { MirrorEngine.setCamera(it) })
    }) {
        Hint("Use this phone as your Mac's webcam.")
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
            listOf(false to "Front", true to "Back").forEachIndexed { i, (back, label) ->
                SegmentedButton(
                    selected = state.cameraBack == back,
                    onClick = { MirrorEngine.setCamera(state.cameraOn, back) },
                    shape = SegmentedButtonDefaults.itemShape(i, 2),
                ) { Text(label) }
            }
        }
    }
}

// MARK: Files

@Composable
private fun FilesCard(state: EngineState, actions: AppActions) {
    var expanded by rememberSaveable { mutableStateOf(true) }
    val arrow by animateFloatAsState(if (expanded) 180f else 0f, label = "arrow")
    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { if (it.isNotEmpty()) MirrorEngine.sendFiles(it) }
    val documents = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { if (it.isNotEmpty()) MirrorEngine.sendFiles(it) }
    Surface(color = MaterialTheme.colorScheme.surfaceContainer, shape = RoundedCornerShape(20.dp), modifier = Modifier.fillMaxWidth()) {
        Column {
            Row(
                Modifier.fillMaxWidth().clickable { expanded = !expanded }.padding(horizontal = 16.dp, vertical = 14.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("Files", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                if (state.received.isNotEmpty()) Text("${state.received.size}", color = MaterialTheme.colorScheme.onSurfaceVariant)
                Icon(Icons.Outlined.ExpandMore, if (expanded) "Collapse" else "Expand", Modifier.rotate(arrow))
            }
            AnimatedVisibility(expanded) {
                Column(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilledTonalButton(enabled = state.connected, onClick = {
                            photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                        }) { Text("Send Photos") }
                        FilledTonalButton(enabled = state.connected, onClick = { documents.launch(arrayOf("*/*")) }) { Text("Send Files") }
                    }
                    state.transfer?.let { Hint(it) }
                    if (state.received.isEmpty()) {
                        Hint("Files from your Mac are saved in Downloads, in the Mirror Howl folder.")
                    } else {
                        Text("Received", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        state.received.take(50).forEachIndexed { i, item ->
                            if (i > 0) HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                            ReceivedRow(item, actions)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ReceivedRow(item: ReceivedItem, actions: AppActions) {
    val context = LocalContext.current
    val icon: ImageVector = when {
        item.mimeType?.startsWith("image/") == true -> Icons.Outlined.Image
        item.mimeType?.startsWith("video/") == true -> Icons.Outlined.Movie
        else -> Icons.AutoMirrored.Outlined.InsertDriveFile
    }
    Row(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable { actions.open(item.uri, item.mimeType) }.padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(icon, null, tint = MaterialTheme.colorScheme.primary)
        Spacer(Modifier.size(12.dp))
        Column(Modifier.weight(1f)) {
            Text(item.name, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            val size = Formatter.formatShortFileSize(context, item.size)
            val age = DateUtils.getRelativeTimeSpanString(item.addedSeconds * 1000, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS)
            Text("$size, $age", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Start)
        }
        IconButton(onClick = { actions.share(item.uri, item.mimeType) }) { Icon(Icons.Outlined.Share, "Share") }
    }
}
