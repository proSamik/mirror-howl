package io.github.prosamik.mirrorhowl.service

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import io.github.prosamik.mirrorhowl.net.DeviceAdvertiser
import io.github.prosamik.mirrorhowl.net.DiscoveredMac
import io.github.prosamik.mirrorhowl.net.InviteConnection
import io.github.prosamik.mirrorhowl.net.MacFinder
import io.github.prosamik.mirrorhowl.net.MirrorConnection
import io.github.prosamik.mirrorhowl.net.PeerFinder
import io.github.prosamik.mirrorhowl.net.PeerListener
import io.github.prosamik.mirrorhowl.net.PeerSession
import io.github.prosamik.mirrorhowl.net.Settings
import io.github.prosamik.mirrorhowl.protocol.PeerCredential
import io.github.prosamik.mirrorhowl.protocol.PeerCredentials
import io.github.prosamik.mirrorhowl.protocol.PeerInfo
import io.github.prosamik.mirrorhowl.protocol.PeerList
import io.github.prosamik.mirrorhowl.protocol.SendChoice
import io.github.prosamik.mirrorhowl.protocol.SendTarget
import io.github.prosamik.mirrorhowl.protocol.SendTargets
import io.github.prosamik.mirrorhowl.protocol.ReceivedShare
import io.github.prosamik.mirrorhowl.protocol.ShareItem
import io.github.prosamik.mirrorhowl.protocol.ShareItems
import io.github.prosamik.mirrorhowl.protocol.AppState
import io.github.prosamik.mirrorhowl.protocol.ApprovalPairing
import io.github.prosamik.mirrorhowl.protocol.CameraCapabilities
import io.github.prosamik.mirrorhowl.protocol.CameraCommand
import io.github.prosamik.mirrorhowl.protocol.CameraSettings
import io.github.prosamik.mirrorhowl.protocol.CameraStatus
import io.github.prosamik.mirrorhowl.protocol.Channel
import io.github.prosamik.mirrorhowl.protocol.ControlResult
import io.github.prosamik.mirrorhowl.protocol.ControlState
import io.github.prosamik.mirrorhowl.protocol.FileAck
import io.github.prosamik.mirrorhowl.protocol.FileWait
import io.github.prosamik.mirrorhowl.protocol.HoldNotices
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.Gesture
import io.github.prosamik.mirrorhowl.protocol.GetUITree
import io.github.prosamik.mirrorhowl.protocol.GlobalActionRequest
import io.github.prosamik.mirrorhowl.protocol.RotateAction
import io.github.prosamik.mirrorhowl.protocol.Hello
import io.github.prosamik.mirrorhowl.protocol.InputText
import io.github.prosamik.mirrorhowl.protocol.MessageType
import io.github.prosamik.mirrorhowl.protocol.MirrorProtocol
import io.github.prosamik.mirrorhowl.protocol.PairApprovalRequest
import io.github.prosamik.mirrorhowl.protocol.PairChallenge
import io.github.prosamik.mirrorhowl.protocol.PairDecision
import io.github.prosamik.mirrorhowl.protocol.PairInvite
import io.github.prosamik.mirrorhowl.protocol.PairLink
import io.github.prosamik.mirrorhowl.protocol.PairRequest
import io.github.prosamik.mirrorhowl.protocol.PairResult
import io.github.prosamik.mirrorhowl.protocol.TouchEvent
import io.github.prosamik.mirrorhowl.protocol.UiTree
import io.github.prosamik.mirrorhowl.protocol.VideoFeedback
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Everything the screen shows. */
data class EngineState(
    val paired: Boolean = false,
    val macName: String? = null,
    val connected: Boolean = false,
    val status: String = "Not connected",
    val pairing: Boolean = false,
    val pairingError: String? = null,
    val sharing: Boolean = false,
    val sharingStarting: Boolean = false,
    val transport: String? = null,
    val cameraOn: Boolean = false,
    val cameraBack: Boolean = false,
    val control: Boolean = false,
    val transfer: String? = null,
    val received: List<ReceivedItem> = emptyList(),
    /** One message for the person, in plain words; cleared when the problem goes away. */
    val message: String? = null,
    /** Pairing by approval, asked from here: the number both screens show while the Mac's user decides. */
    val approvalNumber: String? = null,
    /** A Mac asking to pair (its invite): the person allows it here. */
    val invite: InvitePrompt? = null,
    /** A scanned or opened pairing link, waiting for the person to confirm. */
    val pendingLink: PairLink? = null,
    /** "Send to": the Mac and the other paired devices (docs/file-sharing.md). */
    val sendTargets: List<SendTarget> = emptyList(),
    /** What "Send to" has checked: the Mac unless the person picked another device since the last send. */
    val sendChoice: SendChoice = SendChoice(),
    /** Items shared from another app, waiting for the person to pick where they go. */
    val pendingShare: List<Uri>? = null,
    /** Links and text shared from another app with [pendingShare] (that list is then empty when there are no files). */
    val pendingTexts: List<String> = emptyList(),
    /** Links and texts received, newest first. */
    val receivedItems: List<ReceivedShare> = emptyList(),
) {
    /** Where files go now: the row checked in "Send to". */
    val sendTarget: SendTarget? get() = sendChoice.selected
}

data class InvitePrompt(val macName: String, val number: String)

/**
 * The app's core, one per process: the connection to the paired Mac (role "app"), pairing, screen sharing, the camera,
 * files and control. State changes run on the main thread; the UI observes [state].
 */
@SuppressLint("StaticFieldLeak") // holds the application context only
object MirrorEngine {
    private const val TAG = "MirrorEngine"
    private lateinit var app: Context
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor { Thread(it, "mirror-files") }
    lateinit var settings: Settings
        private set
    lateinit var finder: MacFinder
        private set
    private lateinit var advertiser: DeviceAdvertiser
    private val _state = MutableStateFlow(EngineState())
    val state: StateFlow<EngineState> = _state

    private var connection: MirrorConnection? = null
    private var pairingConnection: MirrorConnection? = null
    private var sharer: ScreenSharer? = null
    private var camera: CameraStreamer? = null
    private var receiver: Files.Receiver? = null
    private var reconnectDelayMs = 2_000L
    private var readyAt = 0L
    private var reconnect: Runnable? = null
    private var inFront = false
    private var nextTransferId = 1L
    private val fileAcks = ConcurrentHashMap<Long, (FileAck) -> Unit>()
    /** `fileWait` from the Mac per transfer: the target is away and the Mac holds it, or it is back. */
    private val fileWaits = ConcurrentHashMap<Long, (FileWait) -> Unit>()
    // A Mac's invite: shown (prompt) or allowed and waiting for the token (accepted).
    private var invite: Pair<InviteConnection, PairInvite>? = null
    private var acceptedInvite: Pair<InviteConnection, PairInvite>? = null
    // Sharing with other devices: the ones connected to the Mac now, and direct links (docs/file-sharing.md).
    @Volatile private var macPeers: List<PeerInfo> = emptyList()
    private lateinit var peerFinder: PeerFinder
    private var peerListener: PeerListener? = null

    fun init(context: Context) {
        if (::app.isInitialized) return
        app = context.applicationContext
        settings = Settings(app)
        finder = MacFinder(app)
        advertiser = DeviceAdvertiser(app)
        _state.update { it.copy(paired = settings.isPaired, macName = settings.macName, control = ControlService.isOn) }
        // The paired Mac found again on the network, often because its app just restarted: not connected, connect now
        // instead of at the next retry; connected, check the connection still answers (a restarted Mac leaves it dead).
        // Screen sharing outlives a short drop (ScreenSharer reconnects for 30 s), so it is told too.
        finder.onResolved = { mac ->
            post {
                if (settings.isPaired && mac.name == settings.macServiceName) {
                    sharer?.macFound() // sharing that lost the Mac connects again now
                    val c = connection
                    when {
                        c?.isReady == true -> c.checkAlive()
                        c?.state == MirrorConnection.State.Connecting -> {}
                        else -> connect()
                    }
                }
            }
        }
        finder.start()
        peerFinder = PeerFinder(app)
        Thread {
            // The finder's results feed "Send to".
            kotlinx.coroutines.runBlocking { peerFinder.peers.collect { post { refreshTargets() } } }
        }.apply { isDaemon = true; name = "mirror-peer-watch" }.start()
        refreshReceived()
        _state.update { it.copy(receivedItems = settings.receivedItems) }
        updateDirect()
        if (settings.isPaired) connect()
    }

    private fun post(block: () -> Unit) { if (Looper.myLooper() == Looper.getMainLooper()) block() else main.post(block) }

    // MARK: Pairing

    /**
     * Pairs with a Mac: by approval when [code] is null (both screens show a number and the Mac's user allows it), else
     * with the 6-digit code the Mac shows. Tries [DiscoveredMac.extra] (a link's hosts, a typed address), then NSD.
     */
    fun pair(mac: DiscoveredMac, code: String?) = post {
        val addresses = (mac.extra + listOfNotNull(mac.address ?: finder.find(mac.id.orEmpty(), mac.name)?.address))
            .distinctBy { "${it.hostString}:${it.port}" }
        if (addresses.isEmpty()) { _state.update { it.copy(pairingError = "Still looking for ${mac.name}. Try again in a moment.") }; return@post }
        pairingConnection?.close()
        _state.update { it.copy(pairing = true, pairingError = null, approvalNumber = null) }
        val name = ScreenGeometry.deviceName(app)
        val nonce = ApprovalPairing.makeNonce()
        val opening = if (code != null) {
            MirrorConnection.Opening.Pair(PairRequest(code = code.filter(Char::isDigit), deviceId = settings.deviceId, deviceName = name))
        } else {
            MirrorConnection.Opening.Approval(PairApprovalRequest(deviceFamily = "android", deviceId = settings.deviceId, deviceName = name, model = Build.MODEL, nonce = nonce))
        }
        lateinit var c: MirrorConnection
        c = MirrorConnection(opening, addresses, object : MirrorConnection.Listener {
            override fun onPairResult(connection: MirrorConnection, result: PairResult, remote: InetSocketAddress) {
                // Before Ready: the token must be stored first.
                if (result.ok && result.token != null) storePairing(result.token, mac.name, result.macName ?: mac.name, remote)
            }

            override fun onState(connection: MirrorConnection, state: MirrorConnection.State) = post {
                // After pairing this connection is the app connection: its later states are the app's.
                if (MirrorEngine.connection === c) { appStateChanged(c, state); return@post }
                if (pairingConnection !== c) return@post
                when (state) {
                    MirrorConnection.State.Ready -> {
                        pairingConnection = null
                        _state.update { it.copy(pairing = false, approvalNumber = null, paired = true, macName = settings.macName) }
                        updateAdvert()
                        adopt(c) // the Mac trusts this connection already: it becomes the app connection
                    }
                    is MirrorConnection.State.Failed -> {
                        pairingConnection = null
                        _state.update { it.copy(pairing = false, approvalNumber = null, pairingError = state.message) }
                    }
                    else -> {}
                }
            }

            override fun onFrame(connection: MirrorConnection, frame: Frame) {
                if (frame.type != MessageType.PAIR_CHALLENGE) return handleFrame(connection, frame)
                val number = runCatching { frame.decode<PairChallenge>() }.getOrNull()?.let { ApprovalPairing.number(nonce, it.nonce) }
                post { if (pairingConnection === c) _state.update { it.copy(approvalNumber = number) } }
            }
        })
        pairingConnection = c
        c.start()
        // Never spin forever: a code is answered at once (6 s per address to connect); the Mac's user gets a minute to allow.
        val timeoutMs = if (code != null) 15_000L + 6_000L * (addresses.size - 1) else (ApprovalPairing.TIMEOUT_SECONDS + 10) * 1000
        main.postDelayed({
            if (pairingConnection !== c) return@postDelayed
            c.close(); pairingConnection = null
            val error = if (code != null) "The Mac did not answer. Check that it shows a pairing code." else "The Mac did not answer in time. Try again."
            _state.update { it.copy(pairing = false, approvalNumber = null, pairingError = error) }
        }, timeoutMs)
    }

    /** Cancel in the pairing dialog. */
    fun cancelPairing() = post {
        pairingConnection?.close()
        pairingConnection = null
        _state.update { it.copy(pairing = false, approvalNumber = null, pairingError = null) }
    }

    private fun storePairing(token: String, serviceName: String, macName: String, remote: InetSocketAddress?) {
        settings.token = token
        settings.macServiceName = serviceName
        settings.macName = macName
        settings.macHost = remote?.address?.hostAddress
        settings.macPort = remote?.port ?: 0
    }

    // MARK: Pairing link (QR code)

    /** A `mirrorhowl://pair` link from the Camera app, Lens or the scanner; the person confirms it first. */
    fun openLink(link: PairLink) = post { _state.update { it.copy(pendingLink = link, pairingError = null) } }

    fun dismissLink() = post { _state.update { it.copy(pendingLink = null) } }

    /** The Mac of a link: its hosts with its port first, then the Mac NSD found with the link's id (else name). */
    fun macFor(link: PairLink): DiscoveredMac {
        val found = finder.find(link.id, link.name)
        val hosts = link.port?.let { port -> link.hosts.map { InetSocketAddress.createUnresolved(it, port) } }.orEmpty()
        return DiscoveredMac(link.name, found?.address, link.id.ifEmpty { null }, hosts)
    }

    // MARK: Invites (pairing by approval, asked by the Mac)

    /** Advertise while the app is in front and not paired, so the Mac lists this phone; stop otherwise. */
    private fun updateAdvert() {
        if (!inFront || settings.isPaired) { advertiser.stop(); return }
        val name = ScreenGeometry.deviceName(app)
        advertiser.start(name, ApprovalPairing.advertTxt(settings.deviceId, name, Build.MODEL)) { conn -> post { accept(conn) } }
    }

    private fun accept(conn: InviteConnection) {
        val nonce = ApprovalPairing.makeNonce()
        conn.onFrame = { frame -> post { inviteFrame(conn, frame, nonce) } }
        conn.onClose = {
            post {
                if (invite?.first === conn) { invite = null; _state.update { it.copy(invite = null) } }
                if (acceptedInvite?.first === conn) acceptedInvite = null
            }
        }
        conn.start()
        // An invite never stays open longer than the prompt.
        main.postDelayed({ conn.close() }, (ApprovalPairing.TIMEOUT_SECONDS + 10) * 1000)
    }

    private fun inviteFrame(conn: InviteConnection, frame: Frame, nonce: String) {
        when (frame.type) {
            MessageType.PAIR_INVITE -> {
                val pi = runCatching { frame.decode<PairInvite>() }.getOrNull()
                val number = pi?.let { ApprovalPairing.number(nonce, it.nonce) }
                // One prompt at a time, only while not paired and not pairing from here.
                if (pi == null || number == null || pi.protocolVersion != MirrorProtocol.VERSION || settings.isPaired ||
                    _state.value.pairing || invite != null || acceptedInvite != null
                ) {
                    conn.send(Frame.json(MessageType.PAIR_DECISION, PairDecision(allow = false)), thenClose = true)
                    return
                }
                conn.send(Frame.json(MessageType.PAIR_CHALLENGE, PairChallenge(nonce)))
                invite = conn to pi
                _state.update { it.copy(invite = InvitePrompt(pi.macName, number)) }
            }
            MessageType.PAIR_RESULT -> {
                val (accepted, pi) = acceptedInvite?.takeIf { it.first === conn } ?: return
                acceptedInvite = null
                accepted.close()
                val result = runCatching { frame.decode<PairResult>() }.getOrNull()
                val token = result?.token
                if (result?.ok != true || token.isNullOrEmpty()) {
                    _state.update { it.copy(message = result?.error ?: "Pairing failed.") }
                    return
                }
                storePairing(token, pi.serviceName, result.macName ?: pi.macName, null)
                _state.update { it.copy(paired = true, macName = settings.macName) }
                updateAdvert()
                connect()
            }
            // The Mac's user clicked Cancel.
            MessageType.GOODBYE -> conn.close()
            else -> {}
        }
    }

    /** Allow or Don't Allow in the invite prompt. Allowing tells the Mac who this phone is; it answers with the token. */
    fun answerInvite(allow: Boolean) = post {
        val (conn, pi) = invite ?: return@post
        invite = null
        _state.update { it.copy(invite = null) }
        if (!allow) { conn.send(Frame.json(MessageType.PAIR_DECISION, PairDecision(allow = false)), thenClose = true); return@post }
        acceptedInvite = conn to pi
        val decision = PairDecision(allow = true, deviceFamily = "android", deviceId = settings.deviceId, deviceName = ScreenGeometry.deviceName(app), model = Build.MODEL)
        conn.send(Frame.json(MessageType.PAIR_DECISION, decision))
    }

    fun clearPairingError() = _state.update { it.copy(pairingError = null) }

    fun forgetMac() = post {
        stopSharing()
        stopCamera()
        connection?.close("This phone forgot the Mac.")
        connection = null
        reconnect?.let { main.removeCallbacks(it) }
        settings.forgetMac()
        _state.update { EngineState(received = it.received, control = it.control) }
        macPeers = emptyList()
        updateDirect()
        refreshTargets()
        updateAdvert()
        MirrorService.refresh(app)
    }

    // MARK: The app connection

    private fun addresses(): List<InetSocketAddress> = listOfNotNull(
        settings.macServiceName?.let { finder.addressOf(it) },
        settings.lastAddress(),
    ).distinctBy { "${it.hostString}:${it.port}" }

    private fun hello(role: String) = settings.token?.let {
        Hello(deviceId = settings.deviceId, deviceName = ScreenGeometry.deviceName(app), features = if (role == "app") listOf(MirrorProtocol.FEATURE_PEERS, MirrorProtocol.FEATURE_ITEMS, MirrorProtocol.FEATURE_HOLD) else null,
            role = role, token = it)
    }

    fun connect() = post {
        val hello = hello("app") ?: return@post
        reconnect?.let { main.removeCallbacks(it) }
        connection?.close()
        _state.update { it.copy(status = "Connecting to ${settings.macName ?: "your Mac"}") }
        val c = MirrorConnection(MirrorConnection.Opening.Hello(hello), addresses(), appListener)
        connection = c
        c.start()
        MirrorService.refresh(app)
    }

    private val appListener = object : MirrorConnection.Listener {
        override fun onState(connection: MirrorConnection, state: MirrorConnection.State) = post { appStateChanged(connection, state) }
        override fun onFrame(connection: MirrorConnection, frame: Frame) = handleFrame(connection, frame)
    }

    private fun adopt(c: MirrorConnection) {
        connection?.close()
        connection = c
        appStateChanged(c, MirrorConnection.State.Ready)
        MirrorService.refresh(app)
    }

    private fun appStateChanged(c: MirrorConnection, s: MirrorConnection.State) {
        if (c !== connection) return
        when (s) {
            MirrorConnection.State.Ready -> {
                readyAt = SystemClock.elapsedRealtime()
                // Remember the address that worked; the Mac's port changes when its app restarts.
                c.remote?.let { settings.macHost = it.address.hostAddress; settings.macPort = it.port }
                c.macName?.let { if (it != settings.macName) settings.macName = it }
                receiver = Files.Receiver(app, ::fileEvent)
                _state.update { it.copy(connected = true, status = "Connected", macName = settings.macName, message = null) }
                refreshTargets()
                val info = ScreenGeometry.deviceInfo(app, settings.deviceId)
                Log.i(TAG, "screen shape: corners ${info.cornerRadii} dp, cutout ${info.cutout}") // to check what the Mac draws
                c.send(Frame.json(MessageType.DEVICE_INFO, info))
                c.send(Frame.json(MessageType.APP_STATE, AppState(inFront)))
                sendControlState()
                if (_state.value.cameraOn) startCamera(_state.value.cameraBack)
            }
            is MirrorConnection.State.Failed, MirrorConnection.State.Closed -> {
                receiver?.cancelAll(); receiver = null
                macPeers = emptyList()
                fileAcks.values.forEach { it(FileAck("The connection to the Mac ended.", false, null, 0)) }
                fileAcks.clear()
                camera?.stop(); camera = null
                val refused = s is MirrorConnection.State.Failed && s.refused
                _state.update {
                    it.copy(connected = false, cameraOn = it.cameraOn,
                        status = if (refused) "Not paired" else "Reconnecting to ${settings.macName ?: "your Mac"}",
                        message = if (refused) (s as MirrorConnection.State.Failed).message + " Forget the Mac and pair again." else it.message)
                }
                // The Mac forgot this phone: its secrets for the other devices are revoked with it.
                if (refused) setCredentials(emptyList())
                refreshTargets()
                if (!refused) scheduleReconnect()
            }
            else -> {}
        }
    }

    /** Back off 2, 4, 8, 16, 30 s; the NSD lookup runs again so a changed address is found. */
    private fun scheduleReconnect() {
        if (!settings.isPaired) return
        reconnect?.let { main.removeCallbacks(it) }
        // Only a connection that lasted resets the back-off; one the Mac closes at once must not be retried in a tight loop.
        if (readyAt > 0 && SystemClock.elapsedRealtime() - readyAt > 10_000) reconnectDelayMs = 2_000
        readyAt = 0
        val r = Runnable { if (settings.isPaired && _state.value.connected.not()) connect() }
        reconnect = r
        if (reconnectDelayMs >= 8_000) finder.refresh()
        main.postDelayed(r, reconnectDelayMs)
        reconnectDelayMs = minOf(30_000, reconnectDelayMs * 2)
    }

    /** The app came to the front or left it; the Mac uses it to decide whether to go back to another app. */
    fun setInFront(front: Boolean) = post {
        if (front == inFront) return@post
        inFront = front
        updateAdvert()
        connection?.takeIf { it.isReady }?.send(Frame.json(MessageType.APP_STATE, AppState(front)))
        if (front) { refreshReceived(); controlChanged() }
        updateDirect()
    }

    // MARK: Frames from the Mac (reader threads)

    private fun handleFrame(c: MirrorConnection, frame: Frame) {
        if (frame.channel == Channel.FILE) { handleFile(c, frame); return }
        when (frame.type) {
            MessageType.REQUEST_KEYFRAME -> if (frame.channel == Channel.CAMERA) camera?.resendConfig()
            MessageType.VIDEO_FEEDBACK -> runCatching { frame.decode<VideoFeedback>() }.getOrNull()
                ?.takeIf { it.channel == Channel.CAMERA.id }?.let { camera?.reportLoss(it.lossPercent) }
            MessageType.CAMERA_COMMAND -> runCatching { frame.decode<CameraCommand>() }.getOrNull()?.let { cmd ->
                post { if (cmd.on) setCamera(true, cmd.position?.let { it == "back" } ?: _state.value.cameraBack) else setCamera(false) }
            }
            MessageType.CAMERA_SETTINGS -> runCatching { frame.decode<CameraSettings>() }.getOrNull()?.let { s ->
                post {
                    val cam = camera
                    if (cam == null) c.send(Frame.json(MessageType.CAMERA_CAPABILITIES, CameraCapabilities(on = false, lenses = listOf("front", "backWide"))))
                    else cam.apply(s) { caps -> _state.update { it.copy(cameraBack = cam.back) }; c.send(Frame.json(MessageType.CAMERA_CAPABILITIES, caps)) }
                }
            }
            MessageType.OPEN_BROADCAST_PICKER -> post { requestSharing(fromMac = true) }
            MessageType.TOUCH -> runCatching { TouchEvent.decode(frame.payload) }.getOrNull()?.let { e -> post { ControlService.instance?.touch(e) } }
            MessageType.GESTURE -> runCatching { frame.decode<Gesture>() }.getOrNull()?.let { g ->
                post {
                    val svc = ControlService.instance ?: return@post reply(c, g.id, CONTROL_OFF)
                    svc.perform(g) { error -> reply(c, g.id, error) }
                }
            }
            MessageType.GLOBAL_ACTION -> runCatching { frame.decode<GlobalActionRequest>() }.getOrNull()?.let { a ->
                // Rotating needs "Modify system settings", not the accessibility service.
                if (RotateAction.isRotate(a.action)) post { Rotator.rotate(app, a.action) { error -> reply(c, a.id, error) } }
                else post { reply(c, a.id, ControlService.instance?.globalAction(a.action) ?: if (ControlService.isOn) null else CONTROL_OFF) }
            }
            MessageType.INPUT_TEXT -> runCatching { frame.decode<InputText>() }.getOrNull()?.let { t ->
                post {
                    // inputText answers null when it typed: only a missing service means control is off.
                    val svc = ControlService.instance ?: return@post reply(c, t.id, CONTROL_OFF)
                    reply(c, t.id, svc.inputText(t))
                }
            }
            MessageType.GET_UI_TREE -> runCatching { frame.decode<GetUITree>() }.getOrNull()?.let { r ->
                post {
                    val tree = ControlService.instance?.tree(r.id, r.maxNodes ?: 1500)
                        ?: UiTree(CONTROL_OFF, r.id, 0, 1, 0.0, 0.0, false, emptyList())
                    c.send(Frame.json(MessageType.UI_TREE, tree))
                }
            }
            MessageType.PEER_LIST -> runCatching { frame.decode<PeerList>() }.getOrNull()?.let { l -> post { macPeers = l.peers; refreshTargets() } }
            MessageType.PEER_CREDENTIALS -> runCatching { frame.decode<PeerCredentials>() }.getOrNull()?.let { c -> post { setCredentials(c.peers) } }
            else -> Log.d(TAG, "ignored $frame")
        }
    }

    private fun reply(c: MirrorConnection, id: Long, error: String?) =
        c.send(Frame.json(MessageType.CONTROL_RESULT, ControlResult(error = error, id = id, ok = error == null)))

    private const val CONTROL_OFF = "Control is off on the phone. Turn on Mirror Howl in the phone's Accessibility settings."

    /** The accessibility service went on or off. */
    fun controlChanged() = post {
        _state.update { it.copy(control = ControlService.isOn) }
        sendControlState()
    }

    private fun sendControlState() {
        connection?.takeIf { it.isReady }?.send(Frame.json(MessageType.CONTROL_STATE, ControlState(ControlService.isOn, sharer != null)))
    }

    // MARK: Screen sharing

    /**
     * Asks Android for consent (it asks every time; that is required). From the Mac, the control service taps
     * Start on the dialog, so nobody has to touch the phone.
     */
    fun requestSharing(fromMac: Boolean) {
        if (sharer != null || !settings.isPaired) return
        if (fromMac) ControlService.consentDeadline = SystemClock.uptimeMillis() + 10_000
        _state.update { it.copy(sharingStarting = true) }
        app.startActivity(Intent(app, ConsentActivity::class.java).setAction(ConsentActivity.ACTION_SHARE).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    /** The consent dialog's answer. */
    fun onProjectionResult(resultCode: Int, data: Intent?) = post {
        ControlService.consentDeadline = 0
        val hello = hello("broadcast")
        if (resultCode != android.app.Activity.RESULT_OK || data == null || hello == null) {
            _state.update { it.copy(sharingStarting = false) }
            return@post
        }
        // Android needs the mediaProjection service type before the projection is created.
        MirrorService.refresh(app, projection = true)
        val projection = try {
            app.getSystemService(MediaProjectionManager::class.java).getMediaProjection(resultCode, data)
        } catch (e: Exception) {
            Log.e(TAG, "no projection", e); null
        }
        if (projection == null) {
            _state.update { it.copy(sharingStarting = false, message = "Android did not allow screen sharing.") }
            MirrorService.refresh(app)
            return@post
        }
        lateinit var s: ScreenSharer
        s = ScreenSharer(app, projection, hello, { addresses() }, settings.deviceId) { reason ->
            post {
                if (sharer !== s) return@post
                sharer = null
                _state.update { it.copy(sharing = false, sharingStarting = false, transport = null) }
                Log.i(TAG, "sharing ended: $reason")
                sendControlState()
                MirrorService.refresh(app)
            }
        }
        sharer = s
        s.start()
        _state.update { it.copy(sharing = true, sharingStarting = false) }
        sendControlState()
        main.postDelayed({ if (sharer === s) _state.update { it.copy(transport = s.transportLabel) } }, 4_000)
    }

    fun stopSharing() = post { sharer?.stop("Sharing stopped on the phone.") }

    // MARK: Camera

    fun setCamera(on: Boolean, back: Boolean = _state.value.cameraBack) = post {
        if (!on) { stopCamera(); return@post }
        _state.update { it.copy(cameraOn = true, cameraBack = back) }
        startCamera(back)
    }

    private fun startCamera(back: Boolean, fromScreen: Boolean = false) {
        val c = connection?.takeIf { it.isReady } ?: return cameraStatus("The Mac is not connected.")
        val permitted = androidx.core.content.ContextCompat.checkSelfPermission(app, android.Manifest.permission.CAMERA) ==
            android.content.pm.PackageManager.PERMISSION_GRANTED
        if (!permitted || !MirrorService.refresh(app, camera = true)) {
            if (fromScreen) { _state.update { it.copy(cameraOn = false) }; return cameraStatus("Android did not allow the camera. Open Mirror Howl on the phone and try again.") }
            // The permission prompt, and a camera started from the background, need a visible screen: open one a moment.
            app.startActivity(Intent(app, ConsentActivity::class.java).setAction(ConsentActivity.ACTION_CAMERA).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return
        }
        val owner = MirrorService.instance ?: return cameraStatus("The camera could not start.")
        val cam = camera ?: CameraStreamer(app, owner).also { camera = it }
        cam.start(back, c) { error ->
            if (error != null) { cam.stop(); camera = null; _state.update { it.copy(cameraOn = false) } }
            cameraStatus(error)
        }
    }

    /** Called by [ConsentActivity] once it is visible (camera permission granted). */
    fun startCameraFromForeground() = post { if (_state.value.cameraOn) startCamera(_state.value.cameraBack, fromScreen = true) }

    fun cameraDenied() = post { _state.update { it.copy(cameraOn = false) }; cameraStatus("Camera access is off for Mirror Howl. Turn it on in the phone's settings.") }

    private fun stopCamera() {
        camera?.stop(); camera = null
        _state.update { it.copy(cameraOn = false) }
        cameraStatus(null)
        MirrorService.refresh(app)
    }

    private fun cameraStatus(error: String?) {
        val s = _state.value
        if (error != null) _state.update { it.copy(message = error) }
        connection?.takeIf { it.isReady }?.send(
            Frame.json(MessageType.CAMERA_STATUS, CameraStatus(error = error, on = s.cameraOn && camera != null, position = if (s.cameraBack) "back" else "front"))
        )
    }

    // MARK: Files

    private fun handleFile(c: MirrorConnection, frame: Frame) {
        if (frame.type == MessageType.FILE_ACK) {
            runCatching { frame.decode<FileAck>() }.getOrNull()?.let { ack -> fileAcks.remove(ack.transferId)?.invoke(ack) }
            return
        }
        if (frame.type == MessageType.FILE_WAIT) {
            runCatching { frame.decode<FileWait>() }.getOrNull()?.let { w -> fileWaits[w.transferId]?.invoke(w) }
            return
        }
        if (frame.type == MessageType.SHARE_ITEM) {
            val item = runCatching { frame.decode<ShareItem>() }.getOrNull() ?: return
            val error = itemReceived(item, settings.macName ?: "Mac")
            c.send(Frame.json(MessageType.FILE_ACK, FileAck(error, error == null, null, item.itemId), Channel.FILE))
            return
        }
        receiver?.handle(frame)?.let { ack -> c.send(Frame.json(MessageType.FILE_ACK, ack, Channel.FILE)) }
    }

    // MARK: Links and text (like AirDrop)

    /** Any thread. Listed; a notification when the app is not in front. Returns why it was refused, or null. */
    private fun itemReceived(item: ShareItem, fallbackFrom: String): String? {
        ShareItems.problem(item)?.let { return it }
        val from = item.fromName ?: fallbackFrom
        val entry = ReceivedShare(from = from, kind = item.kind, receivedAt = System.currentTimeMillis(), text = item.text, title = item.title)
        post {
            val list = (listOf(entry) + _state.value.receivedItems).take(100)
            settings.receivedItems = list
            val what = if (item.kind == "link") "Link" else "Text"
            _state.update { it.copy(receivedItems = list, transfer = "$what from $from") }
            if (!inFront) Notifications.received(app, "$what from $from", ShareItems.headline(item.kind, item.text, item.title))
        }
        return null
    }

    fun removeReceivedItem(item: ReceivedShare) = post {
        val list = _state.value.receivedItems.filterNot { it == item }
        settings.receivedItems = list
        _state.update { it.copy(receivedItems = list) }
    }

    /** On the io thread: links and texts over [write], each waiting for its ack from [acks]. False when one failed. */
    private fun sendItems(texts: List<String>, name: String, to: String?, direct: Boolean, write: (Frame) -> Unit,
                          register: (Long, java.util.concurrent.LinkedBlockingQueue<FileAck>) -> Unit): Boolean {
        for (t in texts) {
            val id = nextTransferId++
            val q = java.util.concurrent.LinkedBlockingQueue<FileAck>()
            var item = ShareItems.make(id, t).copy(to = to)
            if (direct) item = item.copy(from = settings.deviceId, fromName = ScreenGeometry.deviceName(app))
            ShareItems.problem(item)?.let { p -> _state.update { it.copy(transfer = p) }; return false }
            register(id, q)
            // The device is away: the Mac holds the link or text and delivers it when Mirror Howl opens there.
            var held = false
            if (!direct) fileWaits[id] = { w -> if (w.waiting) { held = true; q.put(FileAck(null, true, null, id)) } }
            write(Frame.json(MessageType.SHARE_ITEM, item, Channel.FILE))
            val ack = try { q.poll(30, TimeUnit.SECONDS) } finally { fileWaits.remove(id) }
            if (ack?.ok != true) { _state.update { it.copy(transfer = ack?.error ?: "$name did not confirm.") }; return false }
            _state.update { it.copy(transfer = if (held) HoldNotices.heldItem(name) else "Sent a ${item.kind} to $name") }
        }
        return true
    }

    private fun fileEvent(e: Files.Receiver.Event) = post {
        when (e) {
            is Files.Receiver.Event.Started -> _state.update { it.copy(transfer = "Receiving ${e.name}") }
            is Files.Receiver.Event.Progress -> _state.update { it.copy(transfer = "Receiving ${e.name} (${percent(e.received, e.total)}%)") }
            is Files.Receiver.Event.Finished -> {
                _state.update { it.copy(transfer = "Received ${e.item.name}" + (e.from?.let { f -> " from $f" } ?: "")) }
                refreshReceived()
                // Like links and text: a notification when the app is not in front.
                if (!inFront) {
                    val mime = e.item.mimeType.orEmpty()
                    val what = when { mime.startsWith("image/") -> "Photo"; mime.startsWith("video/") -> "Video"; else -> "File" }
                    Notifications.received(app, "$what from ${e.from ?: settings.macName ?: "Mac"}", e.item.name)
                }
            }
            is Files.Receiver.Event.Failed -> _state.update { it.copy(transfer = "Could not receive ${e.name}: ${e.error}") }
        }
    }

    private fun percent(a: Long, b: Long) = if (b > 0) (a * 100 / b).toInt() else 100

    fun refreshReceived() { io.execute { val list = Files.list(app); _state.update { it.copy(received = list) } } }

    // MARK: Sending (to the Mac, through it, or directly)

    private fun setCredentials(peers: List<PeerCredential>) {
        if (peers == settings.peerCredentials) return
        settings.peerCredentials = peers
        updateDirect()
        refreshTargets()
    }

    /** "Send to" after any change: the Mac connection, the peer list, credentials, devices found nearby. */
    private fun refreshTargets() {
        val s = _state.value
        val targets = SendTargets.list(settings.macName ?: "Mac", s.connected, macPeers, settings.peerCredentials,
            if (::peerFinder.isInitialized) peerFinder.peers.value.keys else emptySet())
        _state.update { it.copy(sendTargets = targets, sendChoice = it.sendChoice.update(targets)) }
    }

    /**
     * Takes files from other paired devices while the app's service runs (it keeps the Mac connection anyway, so this
     * adds no wake-ups), and looks for them only while the app is in front.
     */
    private fun updateDirect() {
        val creds = settings.peerCredentials
        val on = settings.isPaired && creds.isNotEmpty()
        if (on && peerListener == null) {
            peerListener = PeerListener(app, settings.deviceId, ScreenGeometry.deviceName(app), { settings.peerCredentials }) { session -> acceptPeer(session) }
                .also { it.start() }
        } else if (!on) {
            peerListener?.stop(); peerListener = null
        }
        if (on && (inFront || testLooking)) peerFinder.start() else peerFinder.stop()
    }

    private fun acceptPeer(session: PeerSession) {
        val r = Files.Receiver(app, ::fileEvent)
        session.onFrame = { s, frame ->
            if (frame.type == MessageType.SHARE_ITEM) {
                runCatching { frame.decode<ShareItem>() }.getOrNull()?.let { item ->
                    val error = itemReceived(item, s.peer?.name ?: "Another device")
                    runCatching { s.send(Frame.json(MessageType.FILE_ACK, FileAck(error, error == null, null, item.itemId), Channel.FILE)) }
                }
            } else if (frame.channel == Channel.FILE) {
                r.handle(frame)?.let { ack -> runCatching { s.send(Frame.json(MessageType.FILE_ACK, ack, Channel.FILE)) } }
            }
        }
        session.onClose = { _, _, _ -> r.cancelAll() }
    }

    fun chooseTarget(id: String) = _state.update { it.copy(sendChoice = it.sendChoice.pick(id)) }

    /** For tests from adb, debug builds only (see MainActivity): deletes this app's test files in Downloads/Mirror Howl and test links and texts. */
    fun cleanTestData() {
        io.execute {
            for (item in Files.list(app)) {
                if (item.name.startsWith("mh-test-") || item.name.startsWith("mh-agent-test-")) runCatching { app.contentResolver.delete(item.uri, null, null) }
            }
            post {
                val list = _state.value.receivedItems.filterNot { it.text.contains("mh-test") }
                settings.receivedItems = list
                _state.update { it.copy(receivedItems = list) }
                refreshReceived()
                Log.i(TAG, "test data cleaned")
            }
        }
    }

    @Volatile private var testLooking = false

    /** For tests from adb, debug builds only (see MainActivity): looks for the target up to 30 s (direct ones too), then sends to it. */
    fun testSend(id: String, uris: List<Uri>, texts: List<String>) {
        testLooking = true
        post { updateDirect() }
        Thread {
            repeat(30) {
                post { refreshTargets() }
                Thread.sleep(1_000)
                if (_state.value.sendTargets.any { it.id == id && it.available }) {
                    Log.i(TAG, "send test: to $id")
                    chooseTarget(id)
                    sendFiles(uris, texts)
                    io.execute { testLooking = false; post { updateDirect() } }
                    return@Thread
                }
            }
            Log.i(TAG, "send test: $id not reachable")
            testLooking = false
            post { updateDirect() }
        }.start()
    }

    /**
     * Shared from another app: straight to the Mac when it is the only place to go (as before), else ask first, with
     * the Mac checked (never the device of an earlier share).
     */
    fun share(uris: List<Uri>, texts: List<String> = emptyList()) = post {
        refreshTargets()
        _state.update { it.copy(sendChoice = SendChoice.fresh(it.sendTargets)) }
        if (SendTargets.needsChoice(_state.value.sendTargets)) _state.update { it.copy(pendingShare = uris, pendingTexts = texts) }
        else sendFiles(uris, texts)
    }

    /** Send in the "Send to" dialog, drawn while [shownId] was checked: sends there only, and only if it still is. */
    fun confirmShare(shownId: String) = post {
        val s = _state.value
        val uris = s.pendingShare ?: return@post
        val target = s.sendChoice.confirm(shownId) ?: return@post
        _state.update { it.copy(pendingShare = null, pendingTexts = emptyList()) }
        sendFiles(uris, s.pendingTexts, target)
    }

    fun cancelShare() = _state.update { it.copy(pendingShare = null, pendingTexts = emptyList()) }

    /**
     * Sends files one after another to [target] (the row checked in "Send to"): the Mac, another device through it, or
     * directly. "Send to" then starts on the Mac again.
     */
    fun sendFiles(uris: List<Uri>, texts: List<String> = emptyList(), target: SendTarget? = _state.value.sendTarget) {
        _state.update { it.copy(sendChoice = SendChoice.fresh(it.sendTargets)) }
        io.execute {
            when (target?.route) {
                "direct" -> sendDirect(uris, texts, target)
                null -> _state.update { it.copy(transfer = "Connect to the Mac to send files.") }
                else -> {
                    var ok = true
                    for (uri in uris) if (!sendThroughMac(uri, target)) { ok = false; break }
                    val c = connection?.takeIf { it.isReady }
                    if (ok && texts.isNotEmpty() && c != null) {
                        if (MirrorProtocol.FEATURE_ITEMS !in c.features) _state.update { it.copy(transfer = "Update Mirror Howl on the Mac to send links and text.") }
                        else sendItems(texts, target.title, if (target.route == "relay") target.id else null, false, c::sendAndWait) { id, q -> fileAcks[id] = { a -> q.put(a) } }
                    }
                }
            }
        }
    }

    /** On the io thread. False when the rest should not be tried. */
    private fun sendThroughMac(uri: Uri, target: SendTarget): Boolean {
        val c = connection?.takeIf { it.isReady } ?: run { _state.update { it.copy(transfer = "Connect to the Mac to send files.") }; return false }
        val relay = target.route == "relay"
        val to = if (relay) " to ${target.title}" else ""
        val id = nextTransferId++
        val acks = java.util.concurrent.LinkedBlockingQueue<FileAck>()
        // While the Mac holds the file for an away device, the rest waits here (the bytes go once it is back).
        val gate = Object()
        var held = false
        var everHeld = false
        fileAcks[id] = { acks.put(it); synchronized(gate) { held = false; gate.notifyAll() } }
        fileWaits[id] = { w ->
            synchronized(gate) { held = w.waiting; if (w.waiting) everHeld = true; gate.notifyAll() }
            if (w.waiting) _state.update { it.copy(transfer = w.message ?: HoldNotices.waiting(target.title)) }
        }
        val started = SystemClock.elapsedRealtime()
        try {
            val name = Files.send(app, uri, id, c::sendAndWait, to = if (relay) target.id else null,
                stop = {
                    synchronized(gate) { while (held && acks.isEmpty()) gate.wait(1000) }
                    acks.peek()?.takeIf { !it.ok }?.let { it.error ?: "Not delivered." }
                }) { n, sent, total ->
                _state.update { it.copy(transfer = "Sending $n$to (${percent(sent, total)}%)") }
            }
            var result = acks.poll(if (relay) 300 else 120, TimeUnit.SECONDS)
            // A held file's answer can take up to the hold limit.
            while (result == null && synchronized(gate) { everHeld } &&
                SystemClock.elapsedRealtime() - started < (HoldNotices.HOLD_LIMIT_SECONDS + 300) * 1000) {
                result = acks.poll(30, TimeUnit.SECONDS)
            }
            Log.i(TAG, "sent $name to ${target.title} in ${SystemClock.elapsedRealtime() - started} ms: ${result?.ok}")
            _state.update {
                it.copy(transfer = when {
                    result == null -> "${if (relay) target.title else "The Mac"} did not confirm $name."
                    result.ok -> if (relay) "Sent $name to ${target.title}" else "Sent $name to the Mac"
                    relay -> result.error ?: "${target.title} did not take $name."
                    else -> "The Mac could not save $name: ${result.error}"
                })
            }
            return result?.ok == true
        } catch (e: Exception) {
            val early = acks.peek()?.takeIf { !it.ok }?.error
            Log.w(TAG, "send to ${target.title} failed: ${early ?: e.message}")
            _state.update { it.copy(transfer = early ?: "Could not send: ${e.message}") }
            return false
        } finally {
            fileAcks.remove(id)
            fileWaits.remove(id)
        }
    }

    /** On the io thread: one direct link for all the files. */
    private fun sendDirect(uris: List<Uri>, texts: List<String>, target: SendTarget) {
        val credential = settings.peerCredentials.firstOrNull { it.id == target.id }
        // Looked up again: the device's port may have changed since it was found.
        val address = peerFinder.resolveNow(target.id)
        if (credential == null || address == null) { _state.update { it.copy(transfer = "${target.title} is not on this Wi-Fi now.") }; return }
        _state.update { it.copy(transfer = "Connecting to ${credential.name}") }
        Log.i(TAG, "direct link to ${credential.name} at $address")
        val acks = ConcurrentHashMap<Long, java.util.concurrent.LinkedBlockingQueue<FileAck>>()
        val onFrame: (PeerSession, Frame) -> Unit = { _, frame ->
            if (frame.type == MessageType.FILE_ACK) runCatching { frame.decode<FileAck>() }.getOrNull()?.let { a -> acks[a.transferId]?.put(a) }
        }
        val session = try {
            try {
                PeerSession.connect(address, credential, settings.deviceId, ScreenGeometry.deviceName(app), onFrame) { }
            } catch (e: java.net.ConnectException) {
                // Android's mDNS cache can keep an old port for a while; devices listen on the usual one when it is free.
                if (address.port == MirrorProtocol.PEER_PORT) throw e
                PeerSession.connect(InetSocketAddress(address.address, MirrorProtocol.PEER_PORT), credential, settings.deviceId,
                    ScreenGeometry.deviceName(app), onFrame) { }
            }
        } catch (e: Exception) {
            Log.w(TAG, "direct link to ${credential.name} failed: ${e.message}")
            _state.update { it.copy(transfer = "Could not reach ${credential.name}: ${e.message}") }
            return
        }
        Log.i(TAG, "direct link to ${credential.name} is up")
        try {
            for (uri in uris) {
                val id = nextTransferId++
                val q = java.util.concurrent.LinkedBlockingQueue<FileAck>().also { acks[id] = it }
                val started = SystemClock.elapsedRealtime()
                val name = Files.send(app, uri, id, session::send, from = settings.deviceId, fromName = ScreenGeometry.deviceName(app),
                    stop = { q.peek()?.takeIf { !it.ok }?.let { it.error ?: "Not delivered." } }) { n, sent, total ->
                    _state.update { it.copy(transfer = "Sending $n to ${credential.name} (${percent(sent, total)}%)") }
                }
                val result = q.poll(120, TimeUnit.SECONDS)
                Log.i(TAG, "sent $name directly in ${SystemClock.elapsedRealtime() - started} ms: ${result?.ok}")
                if (result?.ok != true) {
                    _state.update { it.copy(transfer = result?.error ?: "${credential.name} did not confirm $name.") }
                    return
                }
                _state.update { it.copy(transfer = "Sent $name to ${credential.name}") }
            }
            sendItems(texts, credential.name, null, true, session::send) { id, q -> acks[id] = q }
        } catch (e: Exception) {
            Log.w(TAG, "direct send to ${credential.name} failed: ${e.message}")
            _state.update { it.copy(transfer = "Could not send to ${credential.name}: ${e.message}") }
        } finally {
            session.close()
        }
    }

    fun dismissMessage() = _state.update { it.copy(message = null) }
}
