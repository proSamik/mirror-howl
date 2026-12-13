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
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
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
import androidx.compose.material.icons.automirrored.outlined.Notes
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.Laptop
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.RadioButton
import androidx.compose.foundation.selection.selectable
import androidx.compose.ui.semantics.Role
import io.github.prosamik.mirrorhowl.protocol.SendTargets
import io.github.prosamik.mirrorhowl.protocol.ShareItems
import io.github.prosamik.mirrorhowl.protocol.ReceivedShare
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalTextStyle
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
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.Hyphens
import androidx.compose.ui.text.style.LineBreak
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import io.github.prosamik.mirrorhowl.R
import io.github.prosamik.mirrorhowl.net.DiscoveredMac
import io.github.prosamik.mirrorhowl.protocol.ApprovalPairing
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
    /** Opens an http(s) link in the browser. */
    fun openLink(url: String)
}

/** A pairing in progress from this screen: by approval, or with a code (prefilled from a QR code). No [mac]: typed address. */
private data class PairTarget(val mac: DiscoveredMac?, val byCode: Boolean, val code: String = "")

@Composable
fun AppScreen(actions: AppActions) {
    val state by MirrorEngine.state.collectAsState()
    var scanning by rememberSaveable { mutableStateOf(false) }
    var target by remember { mutableStateOf<PairTarget?>(null) }
    val startPairing = { t: PairTarget ->
        MirrorEngine.clearPairingError()
        target = t
        // By approval the Mac is asked at once; with a code from a QR code too.
        if (t.mac != null && (!t.byCode || t.code.length == 6)) MirrorEngine.pair(t.mac, t.code.takeIf { t.byCode })
    }
    if (scanning) {
        QrScannerScreen(onLink = { scanning = false; MirrorEngine.openLink(it) }, onClose = { scanning = false }, openAppInfo = actions::openAppInfo)
        return
    }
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
                    if (!state.paired) {
                        PairCards(wide, onScan = { scanning = true }, startPairing)
                    } else if (wide) {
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
    target?.let { PairDialog(it, state) { target = null } }
    state.pendingLink?.let { link ->
        AlertDialog(
            onDismissRequest = MirrorEngine::dismissLink,
            title = { Text("Pair with ${link.name}?") },
            text = { Text(if (state.paired) "This replaces the Mac this phone is paired with now." else "This phone and the Mac connect when both are open on the same Wi-Fi.") },
            confirmButton = { TextButton(onClick = { MirrorEngine.dismissLink(); startPairing(PairTarget(MirrorEngine.macFor(link), true, link.code)) }) { OneLine("Pair") } },
            dismissButton = { TextButton(onClick = MirrorEngine::dismissLink) { OneLine("Cancel") } },
        )
    }
    state.pendingShare?.let { uris ->
        AlertDialog(
            onDismissRequest = MirrorEngine::cancelShare,
            title = { Text("Send to") },
            text = {
                Column {
                    val texts = state.pendingTexts
                    val what = if (uris.isEmpty() && texts.size == 1) ShareItems.make(0, texts[0]).let { ShareItems.headline(it.kind, it.text, null) }
                        else (uris.size + texts.size).let { if (it == 1) "1 item" else "$it items" }
                    Text(what, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Spacer(Modifier.size(8.dp))
                    SendToList(state)
                }
            },
            // Names the device it sends to, and sends only there: the row checked when this was drawn.
            confirmButton = {
                val shown = state.sendTarget
                TextButton(enabled = shown != null, onClick = { shown?.let { MirrorEngine.confirmShare(it.id) } }) {
                    OneLine(shown?.let { "Send to ${it.title}" } ?: "Send")
                }
            },
            dismissButton = { TextButton(onClick = MirrorEngine::cancelShare) { OneLine("Cancel") } },
        )
    }
    state.invite?.let { invite ->
        AlertDialog(
            onDismissRequest = { MirrorEngine.answerInvite(false) },
            title = { Text("Pair with ${invite.macName}?") },
            text = { Text("Make sure both show ${ApprovalPairing.spaced(invite.number)}.") },
            confirmButton = { TextButton(onClick = { MirrorEngine.answerInvite(true) }) { OneLine("Allow") } },
            dismissButton = { TextButton(onClick = { MirrorEngine.answerInvite(false) }) { OneLine("Don't Allow") } },
        )
    }
}

@Composable
private fun ColumnScope.LeftColumn(state: EngineState, actions: AppActions) {
    MacCard(state)
    ScreenCard(state)
    ControlCard(state, actions)
}

@Composable
private fun ColumnScope.RightColumn(state: EngineState, actions: AppActions) {
    CameraCard(state)
    FilesCard(state, actions)
}

/** Compact top bar: the wolf icon and the name, content right below. */
@Composable
private fun Header() {
    Row(Modifier.fillMaxWidth().padding(top = 8.dp, bottom = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Image(
            painterResource(R.drawable.wolf_icon), contentDescription = null,
            modifier = Modifier.size(30.dp).clip(RoundedCornerShape(7.dp)),
        )
        Spacer(Modifier.size(10.dp))
        Text("Mirror Howl", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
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
private fun Hint(text: String) = IconText(text, color = MaterialTheme.colorScheme.onSurfaceVariant)

// MARK: One-line buttons

/** Button text: always one line, never wrapped or hyphenated. The layouts give it the width it needs. */
@Composable
fun OneLine(text: String, modifier: Modifier = Modifier, style: TextStyle = LocalTextStyle.current) =
    Text(text, modifier, maxLines = 1, softWrap = false, style = style)

/** A button label with an icon, on one line. */
@Composable
private fun IconLabel(icon: ImageVector, text: String) {
    Icon(icon, null, Modifier.size(ButtonDefaults.IconSize))
    Spacer(Modifier.size(ButtonDefaults.IconSpacing))
    OneLine(text)
}

/**
 * Buttons of equal width and height side by side; stacked full width when one label would not fit on one line (large
 * font sizes, narrow screens).
 */
@Composable
private fun EqualButtons(spacing: Dp = 10.dp, content: @Composable () -> Unit) {
    Layout(content) { measurables, constraints ->
        val gap = spacing.roundToPx()
        val width = constraints.maxWidth
        val each = (width - gap * (measurables.size - 1)) / measurables.size.coerceAtLeast(1)
        val inRow = measurables.all { it.maxIntrinsicWidth(Constraints.Infinity) <= each }
        val itemWidth = if (inRow) each else width
        val height = measurables.maxOf { it.minIntrinsicHeight(itemWidth) }
        val placeables = measurables.map { it.measure(Constraints.fixed(itemWidth, height)) }
        val total = if (inRow) height else placeables.size * height + gap * (placeables.size - 1)
        layout(width, total) {
            placeables.forEachIndexed { i, p ->
                if (inRow) p.place(i * (each + gap), 0) else p.place(0, i * (height + gap))
            }
        }
    }
}

// MARK: Pairing

/** Not paired: Scan QR Code first, then the Macs nearby (approval), then Enter a Code. */
@Composable
private fun ColumnScope.PairCards(wide: Boolean, onScan: () -> Unit, startPairing: (PairTarget) -> Unit) {
    val macs by MirrorEngine.finder.macs.collectAsState()
    val finderError by MirrorEngine.finder.error.collectAsState()
    var choosing by remember { mutableStateOf(false) }
    Column(Modifier.widthIn(max = if (wide) 640.dp else Dp.Unspecified).fillMaxWidth().align(Alignment.CenterHorizontally), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Section("Pair with your Mac") {
            Hint("On the Mac, open {icon} Mirror Howl and click Pair New Device. Scan the code it shows, or tap the Mac below.")
            Button(onClick = onScan, modifier = Modifier.fillMaxWidth().heightIn(min = 56.dp)) {
                Icon(Icons.Outlined.QrCodeScanner, null)
                Spacer(Modifier.size(10.dp))
                OneLine("Scan QR Code", style = MaterialTheme.typography.titleMedium)
            }
        }
        Section("Macs nearby") {
            if (macs.isEmpty()) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.size(10.dp))
                    Hint(finderError ?: "Looking for Macs running Mirror Howl on this Wi-Fi.")
                }
            }
            macs.forEach { mac ->
                Row(
                    Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable { startPairing(PairTarget(mac, byCode = false)) }
                        .background(MaterialTheme.colorScheme.surfaceContainerHigh).padding(12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(Icons.Outlined.Laptop, null, tint = MaterialTheme.colorScheme.primary)
                    Spacer(Modifier.size(12.dp))
                    Text(mac.name, Modifier.weight(1f), style = wordsOnly(MaterialTheme.typography.bodyLarge), maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Spacer(Modifier.size(8.dp))
                    OneLine("Pair", style = MaterialTheme.typography.labelLarge.copy(color = MaterialTheme.colorScheme.primary))
                }
            }
            Text(
                "Tap your Mac, then check that both show the same number. Or click Pair next to this phone on the Mac.",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        TextButton(
            onClick = {
                when (macs.size) {
                    0 -> startPairing(PairTarget(null, byCode = true))
                    1 -> startPairing(PairTarget(macs[0], byCode = true))
                    else -> choosing = true
                }
            },
            modifier = Modifier.align(Alignment.CenterHorizontally),
        ) { OneLine("Enter a Code") }
    }
    if (choosing) {
        AlertDialog(
            onDismissRequest = { choosing = false },
            title = { Text("Which Mac?") },
            text = {
                Column {
                    macs.forEach { mac ->
                        Text(
                            mac.name, style = wordsOnly(MaterialTheme.typography.bodyLarge),
                            modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp))
                                .clickable { choosing = false; startPairing(PairTarget(mac, byCode = true)) }.padding(vertical = 12.dp, horizontal = 4.dp),
                        )
                    }
                }
            },
            confirmButton = {},
            dismissButton = { TextButton(onClick = { choosing = false }) { OneLine("Cancel") } },
        )
    }
}

/** Names wrap at spaces only, never inside a word, and never hyphenated. */
private fun wordsOnly(style: TextStyle) = style.copy(lineBreak = LineBreak.Heading, hyphens = Hyphens.None)

/** "host:port" typed by the person. */
private fun parseAddress(text: String): InetSocketAddress? {
    val host = text.substringBeforeLast(':', "").removePrefix("[").removeSuffix("]")
    val port = text.substringAfterLast(':', "").toIntOrNull() ?: return null
    if (host.isEmpty() || port !in 1..65535) return null
    return InetSocketAddress.createUnresolved(host, port)
}

/** Pairing by approval (the number both screens show) or with the 6-digit code; closes itself once paired. */
@Composable
private fun PairDialog(target: PairTarget, state: EngineState, close: () -> Unit) {
    var byCode by remember { mutableStateOf(target.byCode) }
    var code by rememberSaveable { mutableStateOf(target.code) }
    var address by rememberSaveable { mutableStateOf("") }
    var started by remember { mutableStateOf(false) }
    // Done when a pairing that ran here ends without an error.
    LaunchedEffect(state.pairing) {
        if (state.pairing) started = true else if (started && state.pairingError == null && state.paired) close()
    }
    val mac = target.mac ?: parseAddress(address)?.let { DiscoveredMac(it.hostString, extra = listOf(it)) }
    val name = target.mac?.name ?: "your Mac"
    val cancel = { MirrorEngine.cancelPairing(); close() }
    val pair = { if (mac != null && code.length == 6 && !state.pairing) MirrorEngine.pair(mac, code) }
    AlertDialog(
        onDismissRequest = cancel,
        title = { Text("Pair with $name", style = wordsOnly(MaterialTheme.typography.headlineSmall)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (!byCode) {
                    val number = state.approvalNumber
                    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (number != null) {
                            Text("Make sure $name shows", textAlign = TextAlign.Center)
                            Text(ApprovalPairing.spaced(number), fontSize = 36.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold, maxLines = 1, softWrap = false)
                            Text("Then click Allow on the Mac.", textAlign = TextAlign.Center)
                        } else if (state.pairing) {
                            CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 3.dp)
                            Text("Asking $name", textAlign = TextAlign.Center)
                        }
                    }
                    TextButton(onClick = { MirrorEngine.cancelPairing(); byCode = true }, modifier = Modifier.align(Alignment.CenterHorizontally)) {
                        OneLine("Enter a Code Instead")
                    }
                } else {
                    Text("Type the 6-digit code shown on the Mac.")
                    if (target.mac == null) {
                        OutlinedTextField(
                            address, { address = it.trim() }, singleLine = true,
                            label = { Text("Address and port") }, placeholder = { Text("192.168.1.20:52814") },
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                        )
                    }
                    OutlinedTextField(
                        code, { v -> code = v.filter(Char::isDigit).take(6); pair() },
                        singleLine = true, label = { Text("Code") },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                        textStyle = MaterialTheme.typography.headlineSmall.copy(letterSpacing = 0.2.em, fontFamily = FontFamily.Monospace),
                    )
                    if (state.pairing) Row(verticalAlignment = Alignment.CenterVertically) {
                        CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp); Spacer(Modifier.size(8.dp)); Text("Pairing")
                    }
                }
                state.pairingError?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = {
            when {
                byCode -> TextButton(enabled = mac != null && code.length == 6 && !state.pairing, onClick = pair) { OneLine("Pair") }
                !state.pairing && mac != null -> TextButton(onClick = { MirrorEngine.pair(mac, null) }) { OneLine("Try Again") }
            }
        },
        dismissButton = { TextButton(onClick = cancel) { OneLine("Cancel") } },
    )
}

// MARK: Mac

/** The paired Mac: its name (up to two lines, whole words), "Paired, connected", and Forget. */
@Composable
private fun MacCard(state: EngineState) {
    var confirmForget by remember { mutableStateOf(false) }
    Section {
        Row(verticalAlignment = Alignment.CenterVertically) {
            // Large text: the name and status get the icon's room, so the status stays on one line.
            if (LocalDensity.current.fontScale < 1.3f) {
                Icon(Icons.Outlined.Laptop, null, Modifier.size(28.dp), tint = MaterialTheme.colorScheme.primary)
                Spacer(Modifier.size(12.dp))
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    state.macName ?: "Your Mac", style = wordsOnly(MaterialTheme.typography.titleMedium), fontWeight = FontWeight.SemiBold,
                    maxLines = 2, overflow = TextOverflow.Ellipsis,
                )
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(8.dp).clip(CircleShape).background(if (state.connected) Color(0xFF34A853) else Color(0xFFF2A600)))
                    Spacer(Modifier.size(6.dp))
                    Text(
                        if (state.connected) "Paired, connected" else "Paired, not connected",
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            Spacer(Modifier.size(8.dp))
            TextButton(
                onClick = { confirmForget = true }, contentPadding = PaddingValues(horizontal = 8.dp),
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                OneLine("Forget")
            }
        }
        state.message?.let { Message(it) }
    }
    if (confirmForget) {
        AlertDialog(
            onDismissRequest = { confirmForget = false },
            title = { Text("Forget ${state.macName ?: "this Mac"}?", style = wordsOnly(MaterialTheme.typography.headlineSmall)) },
            text = { Text("To use it again, pair with it again.") },
            confirmButton = {
                TextButton(onClick = { confirmForget = false; MirrorEngine.forgetMac() }, colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error)) {
                    OneLine("Forget")
                }
            },
            dismissButton = { TextButton(onClick = { confirmForget = false }) { OneLine("Cancel") } },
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
        val modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
        if (state.sharing) {
            FilledTonalButton(onClick = { MirrorEngine.stopSharing() }, modifier = modifier) { OneLine("Stop Sharing") }
        } else {
            Button(onClick = { MirrorEngine.requestSharing(fromMac = false) }, enabled = state.connected && !state.sharingStarting, modifier = modifier) {
                OneLine("Start Sharing")
            }
        }
        SoundForRecordings()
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
            RotationFromTheMac()
        } else {
            Hint("Let the Mac tap, swipe and type on this phone, and start sharing without you touching it. Turn it on once:")
            Step(1, "Tap Turn On, then switch on {icon} Mirror Howl.")
            if (Build.VERSION.SDK_INT >= 33) {
                Step(2, "If Android says the setting is restricted, tap App Info, open the menu at the top right, choose Allow restricted settings, then try again.")
            }
            EqualButtons {
                Button(onClick = actions::openAccessibilitySettings) { OneLine("Turn On") }
                if (Build.VERSION.SDK_INT >= 33) OutlinedButton(onClick = actions::openAppInfo) { OneLine("App Info") }
            }
        }
    }
}

/** A numbered step. */
@Composable
private fun Step(n: Int, text: String) {
    Row {
        Text("$n.", style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.SemiBold, modifier = Modifier.widthIn(min = 22.dp))
        IconText(text)
    }
}

/** Body text; `{icon}` shows the app icon inline, centred on the line and as tall as the text, so the person knows what to look for. */
@Composable
private fun IconText(text: String, color: Color = Color.Unspecified) {
    val annotated = buildAnnotatedString {
        text.split("{icon}").forEachIndexed { i, part -> if (i > 0) appendInlineContent(INLINE_ICON, "[icon]"); append(part) }
    }
    val icon = InlineTextContent(Placeholder(1.2.em, 1.2.em, PlaceholderVerticalAlign.TextCenter)) {
        Image(painterResource(R.drawable.wolf_icon), null, Modifier.fillMaxSize().clip(RoundedCornerShape(22)))
    }
    Text(annotated, style = MaterialTheme.typography.bodyLarge, color = color, inlineContent = mapOf(INLINE_ICON to icon))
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
                ) { OneLine(label) }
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
                    val choosing = SendTargets.needsChoice(state.sendTargets)
                    Text(if (choosing) "Send to" else "Send to Mac", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    if (choosing) SendToList(state)
                    // Narrow padding keeps the pair side by side at larger font sizes.
                    val padding = PaddingValues(horizontal = 12.dp, vertical = 10.dp)
                    EqualButtons {
                        FilledTonalButton(enabled = state.sendTarget != null, contentPadding = padding, onClick = { documents.launch(arrayOf("*/*")) }) {
                            IconLabel(Icons.AutoMirrored.Outlined.InsertDriveFile, "Files")
                        }
                        FilledTonalButton(enabled = state.sendTarget != null, contentPadding = padding, onClick = {
                            photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                        }) { IconLabel(Icons.Outlined.Image, "Photos") }
                    }
                    state.transfer?.let { Hint(it) }
                    state.receivedItems.take(20).forEach { ReceivedShareRow(it, actions) }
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

/** "Send to": the Mac and the other paired devices; ones that can't be reached now are greyed out with what to do. */
@Composable
private fun SendToList(state: EngineState) {
    val selected = state.sendTarget?.id
    Column {
        state.sendTargets.forEach { t ->
            Row(
                Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp))
                    .selectable(selected = t.id == selected, enabled = t.available, role = Role.RadioButton) { MirrorEngine.chooseTarget(t.id) }
                    .padding(vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                RadioButton(selected = t.id == selected, onClick = null, enabled = t.available)
                Spacer(Modifier.size(8.dp))
                Column(Modifier.weight(1f)) {
                    val color = if (t.available) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant
                    Text(t.title, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    t.note?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                }
            }
        }
    }
}

/** A received link (Open, web links only) or text (Copy). */
@Composable
private fun ReceivedShareRow(item: ReceivedShare, actions: AppActions) {
    val context = LocalContext.current
    val web = if (item.kind == "link") ShareItems.webUrl(item.text) else null
    Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(if (item.kind == "link") Icons.Outlined.Link else Icons.AutoMirrored.Outlined.Notes, null, tint = MaterialTheme.colorScheme.primary)
        Spacer(Modifier.size(12.dp))
        Column(Modifier.weight(1f)) {
            Text(item.headline, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text("From ${item.from}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
        }
        TextButton(onClick = {
            if (web != null) actions.openLink(web.toString())
            else {
                val cm = context.getSystemService(android.content.ClipboardManager::class.java)
                cm.setPrimaryClip(android.content.ClipData.newPlainText("Mirror Howl", item.text))
            }
        }) { OneLine(if (web != null) "Open" else "Copy") }
        IconButton(onClick = { MirrorEngine.removeReceivedItem(item) }) { Icon(Icons.Outlined.Close, "Remove") }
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
