package io.github.prosamik.mirrorhowl.service

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import io.github.prosamik.mirrorhowl.net.DiscoveredMac
import io.github.prosamik.mirrorhowl.net.MacFinder
import io.github.prosamik.mirrorhowl.net.MirrorConnection
import io.github.prosamik.mirrorhowl.net.Settings
import io.github.prosamik.mirrorhowl.protocol.AppState
import io.github.prosamik.mirrorhowl.protocol.CameraCapabilities
import io.github.prosamik.mirrorhowl.protocol.CameraCommand
import io.github.prosamik.mirrorhowl.protocol.CameraSettings
import io.github.prosamik.mirrorhowl.protocol.CameraStatus
import io.github.prosamik.mirrorhowl.protocol.Channel
import io.github.prosamik.mirrorhowl.protocol.ControlResult
import io.github.prosamik.mirrorhowl.protocol.ControlState
import io.github.prosamik.mirrorhowl.protocol.FileAck
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.Gesture
import io.github.prosamik.mirrorhowl.protocol.GetUITree
import io.github.prosamik.mirrorhowl.protocol.GlobalActionRequest
import io.github.prosamik.mirrorhowl.protocol.Hello
import io.github.prosamik.mirrorhowl.protocol.InputText
import io.github.prosamik.mirrorhowl.protocol.MessageType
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
)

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

    fun init(context: Context) {
        if (::app.isInitialized) return
        app = context.applicationContext
        settings = Settings(app)
        finder = MacFinder(app)
        _state.update { it.copy(paired = settings.isPaired, macName = settings.macName, control = ControlService.isOn) }
        finder.start()
        refreshReceived()
        if (settings.isPaired) connect()
    }

    private fun post(block: () -> Unit) { if (Looper.myLooper() == Looper.getMainLooper()) block() else main.post(block) }

    // MARK: Pairing

    /** Pairs with a Mac from the list (NSD) or typed in ("192.168.1.20:51234"). */
    fun pair(mac: DiscoveredMac, code: String) = post {
        val address = mac.address ?: finder.addressOf(mac.name)
        if (address == null) { _state.update { it.copy(pairingError = "Still looking for ${mac.name}. Try again in a moment.") }; return@post }
        pairingConnection?.close()
        _state.update { it.copy(pairing = true, pairingError = null) }
        val request = PairRequest(code = code.filter(Char::isDigit), deviceId = settings.deviceId, deviceName = ScreenGeometry.deviceName(app))
        lateinit var c: MirrorConnection
        c = MirrorConnection(MirrorConnection.Opening.Pair(request), listOf(address), object : MirrorConnection.Listener {
            override fun onPairResult(connection: MirrorConnection, result: PairResult, remote: InetSocketAddress) {
                // Before Ready: the token must be stored first.
                if (result.ok && result.token != null) {
                    settings.token = result.token
                    settings.macServiceName = mac.name
                    settings.macName = result.macName ?: mac.name
                    settings.macHost = remote.address.hostAddress
                    settings.macPort = remote.port
                }
            }

            override fun onState(connection: MirrorConnection, state: MirrorConnection.State) = post {
                // After pairing this connection is the app connection: its later states are the app's.
                if (MirrorEngine.connection === c) { appStateChanged(c, state); return@post }
                if (pairingConnection !== c) return@post
                when (state) {
                    MirrorConnection.State.Ready -> {
                        pairingConnection = null
                        _state.update { it.copy(pairing = false, paired = true, macName = settings.macName) }
                        adopt(c) // the Mac trusts this connection already: it becomes the app connection
                    }
                    is MirrorConnection.State.Failed -> {
                        pairingConnection = null
                        _state.update { it.copy(pairing = false, pairingError = state.message) }
                    }
                    else -> {}
                }
            }

            override fun onFrame(connection: MirrorConnection, frame: Frame) = handleFrame(connection, frame)
        })
        pairingConnection = c
        c.start()
        main.postDelayed({ if (pairingConnection === c) { c.close(); pairingConnection = null; _state.update { it.copy(pairing = false, pairingError = "The Mac did not answer. Check that it shows a pairing code.") } } }, 15_000)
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
        MirrorService.refresh(app)
    }

    // MARK: The app connection

    private fun addresses(): List<InetSocketAddress> = listOfNotNull(
        settings.macServiceName?.let { finder.addressOf(it) },
        settings.lastAddress(),
    ).distinctBy { "${it.hostString}:${it.port}" }

    private fun hello(role: String) = settings.token?.let { Hello(deviceId = settings.deviceId, deviceName = ScreenGeometry.deviceName(app), role = role, token = it) }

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
                c.macName?.let { if (it != settings.macName) settings.macName = it }
                receiver = Files.Receiver(app, ::fileEvent)
                _state.update { it.copy(connected = true, status = "Connected", macName = settings.macName, message = null) }
                c.send(Frame.json(MessageType.DEVICE_INFO, ScreenGeometry.deviceInfo(app, settings.deviceId)))
                c.send(Frame.json(MessageType.APP_STATE, AppState(inFront)))
                sendControlState()
                if (_state.value.cameraOn) startCamera(_state.value.cameraBack)
            }
            is MirrorConnection.State.Failed, MirrorConnection.State.Closed -> {
                receiver?.cancelAll(); receiver = null
                fileAcks.values.forEach { it(FileAck("The connection to the Mac ended.", false, null, 0)) }
                fileAcks.clear()
                camera?.stop(); camera = null
                val refused = s is MirrorConnection.State.Failed && s.refused
                _state.update {
                    it.copy(connected = false, cameraOn = it.cameraOn,
                        status = if (refused) "Not paired" else "Reconnecting to ${settings.macName ?: "your Mac"}",
                        message = if (refused) (s as MirrorConnection.State.Failed).message + " Forget the Mac and pair again." else it.message)
                }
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
        connection?.takeIf { it.isReady }?.send(Frame.json(MessageType.APP_STATE, AppState(front)))
        if (front) { refreshReceived(); controlChanged() }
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
                post { reply(c, a.id, ControlService.instance?.globalAction(a.action) ?: if (ControlService.isOn) null else CONTROL_OFF) }
            }
            MessageType.INPUT_TEXT -> runCatching { frame.decode<InputText>() }.getOrNull()?.let { t ->
                post { reply(c, t.id, ControlService.instance?.let { it.inputText(t) } ?: CONTROL_OFF) }
            }
            MessageType.GET_UI_TREE -> runCatching { frame.decode<GetUITree>() }.getOrNull()?.let { r ->
                post {
                    val tree = ControlService.instance?.tree(r.id, r.maxNodes ?: 1500)
                        ?: UiTree(CONTROL_OFF, r.id, 0, 1, 0.0, 0.0, false, emptyList())
                    c.send(Frame.json(MessageType.UI_TREE, tree))
                }
            }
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
        s = ScreenSharer(app, projection, hello, addresses(), settings.deviceId) { reason ->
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
        receiver?.handle(frame)?.let { ack -> c.send(Frame.json(MessageType.FILE_ACK, ack, Channel.FILE)) }
    }

    private fun fileEvent(e: Files.Receiver.Event) = post {
        when (e) {
            is Files.Receiver.Event.Started -> _state.update { it.copy(transfer = "Receiving ${e.name}") }
            is Files.Receiver.Event.Progress -> _state.update { it.copy(transfer = "Receiving ${e.name} (${percent(e.received, e.total)}%)") }
            is Files.Receiver.Event.Finished -> { _state.update { it.copy(transfer = "Received ${e.item.name}") }; refreshReceived() }
            is Files.Receiver.Event.Failed -> _state.update { it.copy(transfer = "Could not receive ${e.name}: ${e.error}") }
        }
    }

    private fun percent(a: Long, b: Long) = if (b > 0) (a * 100 / b).toInt() else 100

    fun refreshReceived() { io.execute { val list = Files.list(app); _state.update { it.copy(received = list) } } }

    /** Sends files to the Mac one after another (they land in Downloads on the Mac). */
    fun sendFiles(uris: List<Uri>) {
        io.execute {
            for (uri in uris) {
                val c = connection?.takeIf { it.isReady } ?: run { _state.update { it.copy(transfer = "Connect to the Mac to send files.") }; return@execute }
                val id = nextTransferId++
                val ack = java.util.concurrent.LinkedBlockingQueue<FileAck>()
                fileAcks[id] = { ack.put(it) }
                try {
                    val name = Files.send(app, c, uri, id) { n, sent, total -> _state.update { it.copy(transfer = "Sending $n (${percent(sent, total)}%)") } }
                    val result = ack.poll(120, TimeUnit.SECONDS)
                    _state.update {
                        it.copy(transfer = when {
                            result == null -> "The Mac did not confirm $name."
                            result.ok -> "Sent $name to the Mac"
                            else -> "The Mac could not save $name: ${result.error}"
                        })
                    }
                } catch (e: Exception) {
                    _state.update { it.copy(transfer = "Could not send: ${e.message}") }
                } finally {
                    fileAcks.remove(id)
                }
            }
        }
    }

    fun dismissMessage() = _state.update { it.copy(message = null) }
}
