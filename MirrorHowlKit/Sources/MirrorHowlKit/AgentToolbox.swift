import Foundation

/// What agents see in `list_devices` and `get_device_info`.
public struct DeviceSummary: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var model: String
    public var systemVersion: String
    public var screenStreaming: Bool
    public var cameraStreaming: Bool
    /// Screen size in points in the current orientation.
    public var screenWidthPoints: Double
    public var screenHeightPoints: Double
    public var screenWidthPixels: Int
    public var screenHeightPixels: Int
    public var orientation: String
    /// Fast touch and the device's CoreDevice services are connected (input, apps, clipboard, rotation...).
    public var controlReady: Bool
    /// How input reaches the device: "fast touch (CoreDevice)", "not set up", or "none (Android, coming soon)".
    public var inputPath: String
    /// iphone, ipad or android.
    public var family: String
    /// The screen stream as received on the Mac: codec (hevc or h264). Its size is screenWidthPixels x screenHeightPixels.
    public var streamCodec: String?
    /// From SpringBoard's lock state. False when unknown.
    public var isLocked: Bool
    /// The Mirror Howl app on the device is open and connected (needed for files and the camera).
    public var iPadAppConnected: Bool
    /// The device's sound played live on the Mac (nil from Macs that do not know).
    public var sound: DeviceSoundInfo?

    enum CodingKeys: String, CodingKey {
        case id, name, model, systemVersion, screenStreaming, cameraStreaming, screenWidthPoints, screenHeightPoints
        case screenWidthPixels, screenHeightPixels, orientation, controlReady, inputPath, family
        case isLocked = "is_locked"
        case iPadAppConnected, streamCodec, sound
    }

    public init(id: String, name: String, model: String, systemVersion: String, screenStreaming: Bool, cameraStreaming: Bool,
                screenWidthPoints: Double, screenHeightPoints: Double, screenWidthPixels: Int, screenHeightPixels: Int,
                orientation: String, controlReady: Bool, inputPath: String? = nil, isLocked: Bool = false, iPadAppConnected: Bool = false, family: String = "ipad", streamCodec: String? = nil) {
        self.id = id
        self.name = name
        self.model = model
        self.systemVersion = systemVersion
        self.screenStreaming = screenStreaming
        self.cameraStreaming = cameraStreaming
        self.screenWidthPoints = screenWidthPoints
        self.screenHeightPoints = screenHeightPoints
        self.screenWidthPixels = screenWidthPixels
        self.screenHeightPixels = screenHeightPixels
        self.orientation = orientation
        self.controlReady = controlReady
        self.inputPath = inputPath ?? (controlReady ? "fast touch (CoreDevice)" : "not set up")
        self.isLocked = isLocked
        self.iPadAppConnected = iPadAppConnected
        self.family = family
        self.streamCodec = streamCodec
    }
}

/// The device's sound on the Mac, for `get_device_info` and `set_device_sound`.
public struct DeviceSoundInfo: Codable, Sendable, Equatable {
    /// Sound is turned on for this device (the window's speaker button, or set_device_sound).
    public var on: Bool
    /// Volume of this device's sound on the Mac, 0...1 (the Mac's own volume is never changed).
    public var volume: Double
    /// Sound is arriving from the device and playing now.
    public var live: Bool
    /// In plain words: playing, waiting for sound, off, or why there is none.
    public var state: String
    /// Sound arrives this late after the device played it (device to Mac speaker), when measured.
    public var latencyMs: Int?
    /// iPhone and iPad: the device is held silent while the Mac plays its sound (its volume put back afterwards).
    public var deviceSilent: Bool?

    public init(on: Bool, volume: Double, live: Bool, state: String, latencyMs: Int? = nil, deviceSilent: Bool? = nil) {
        self.on = on
        self.volume = volume
        self.live = live
        self.state = state
        self.latencyMs = latencyMs
        self.deviceSilent = deviceSilent
    }
}

/// A screenshot and where it came from.
public struct Screenshot: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// The live stream from the broadcast extension.
        case stream
        /// CoreDevice's screen capture service, used when there is no stream or it is old.
        case device(streamAgeSeconds: Double?)
    }

    public var png: Data
    public var source: Source

    public init(png: Data, source: Source) { self.png = png; self.source = source }

    public var sourceText: String {
        switch source {
        case .stream: return "Screenshot from the live stream."
        case .device(let age?): return "Screenshot from the device's screen capture (the live stream was \(String(format: "%.1f", age)) s old)."
        case .device(nil): return "Screenshot from the device's screen capture (no live stream)."
        }
    }
}

/// A problem the agent can act on. The message is shown to the agent as is.
public struct HubError: Error, LocalizedError, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    public static let noDevice = HubError("No device is connected. On the iPhone or iPad, open Mirror Howl and pair with this Mac. Call list_devices to check.")
    public static func unknownDevice(_ id: String) -> HubError { HubError("No connected device has id \(id). Call list_devices to see the ids.") }
    public static let noScreenFrame = HubError("The device is connected but no screen picture has arrived yet. Call start_screen_share (or tap Start Sharing on the device), then try again.")
    public static let noCameraFrame = HubError("No camera picture has arrived. Call start_camera first (or click Camera in the Mac app), then try again.")
    public static let locked = HubError("The device is locked. Unlock it with Face ID, Touch ID or the passcode; mirroring resumes on its own.")
    public static let appNotConnected = HubError("The Mirror Howl app on the device did not connect. Open it on the device, then try again.")
}

/// The Mac app's view of connected devices. The app implements it; tests use fakes.
public protocol DeviceHub: Sendable {
    func listDevices() async -> [DeviceSummary]
    /// PNG of the screen, upright, scaled down to `maxWidth` if given: the latest stream frame, or a CoreDevice
    /// screenshot when there is no stream or it is old.
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot
    /// JPEG of the latest camera frame.
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data
    /// Control of the device (fast touch and its CoreDevice services). Throws if the device is unknown.
    func control(deviceId: String?) async throws -> DeviceControl
    /// Starts the screen broadcast with no touch on the device.
    func startScreenShare(deviceId: String?) async throws -> String
    /// Asks the broadcast extension to stop.
    func stopScreenShare(deviceId: String?) async throws -> String
    /// Asks the iPad app to turn its camera on or off.
    func setCamera(deviceId: String?, on: Bool, position: CameraPosition?) async throws -> String
    /// Sends a file (a path the Mac app can read, or bytes with a name) to the iPad app.
    func sendFile(deviceId: String?, path: String?, name: String?, data: Data?) async throws -> String
    /// Files the Mac received from devices, newest first.
    func receivedFiles() async -> [ReceivedFileInfo]
    /// iPhone or iPad, for gestures.
    func deviceFamily(deviceId: String?) async -> DeviceFamily
    /// Timings for quick system gestures over fast touch.
    func gestureTuning() async -> FastGestureTuning
    /// What the device camera can do now (asks the device app).
    func cameraCapabilities(deviceId: String?) async throws -> CameraCapabilities
    /// Changes the device camera; returns the new state.
    func setCameraSettings(deviceId: String?, settings: CameraSettings) async throws -> CameraCapabilities
    /// Starts recording the device's screen (nil mode or sound: the Mac app's settings).
    func startRecording(deviceId: String?, mode: RecordingMode?, sound: Bool?) async throws -> RecordingInfo
    /// Stops the recording and finishes its file.
    func stopRecording(deviceId: String?) async throws -> RecordingInfo
    /// Turns the device's sound on the Mac on or off and sets its volume (nil: unchanged).
    func setDeviceSound(deviceId: String?, on: Bool?, volume: Double?) async throws -> DeviceSoundInfo
}

extension DeviceHub {
    public func deviceFamily(deviceId: String?) async -> DeviceFamily { .ipad }
    public func gestureTuning() async -> FastGestureTuning { .standard }
    public func startRecording(deviceId: String?, mode: RecordingMode?, sound: Bool?) async throws -> RecordingInfo {
        throw HubError("Recording is not available in this Mac app.")
    }
    public func stopRecording(deviceId: String?) async throws -> RecordingInfo {
        throw HubError("Recording is not available in this Mac app.")
    }
    public func setDeviceSound(deviceId: String?, on: Bool?, volume: Double?) async throws -> DeviceSoundInfo {
        throw HubError("Device sound is not available in this Mac app.")
    }
}

/// A recording for the start_recording and stop_recording tools.
public struct RecordingInfo: Codable, Sendable, Equatable {
    public var deviceId: String
    public var mode: RecordingMode
    public var sound: Bool
    public var microphone: Bool
    /// Recording now, or finished.
    public var recording: Bool
    /// The file (the first one when there are several).
    public var path: String?
    /// Every file, when the recording was split (Clean mode: the screen turned or changed resolution).
    public var paths: [String]?
    public var durationSeconds: Double
    /// Why sound or the file is missing, or what else to know.
    public var note: String?

    public init(deviceId: String, mode: RecordingMode, sound: Bool, microphone: Bool, recording: Bool, path: String? = nil,
                paths: [String]? = nil, durationSeconds: Double, note: String? = nil) {
        self.deviceId = deviceId
        self.mode = mode
        self.sound = sound
        self.microphone = microphone
        self.recording = recording
        self.path = path
        self.paths = paths
        self.durationSeconds = durationSeconds
        self.note = note
    }
}

/// The MCP tools of the Mac app.
public struct AgentToolbox: MCPToolProvider {
    public let hub: any DeviceHub
    /// Optional pause after an action. None by default: replies come back as soon as the input was sent (agents take a
    /// screenshot when they want to see the result).
    public var settleDelay: Duration

    public init(hub: any DeviceHub, settleDelay: Duration = .zero) {
        self.hub = hub
        self.settleDelay = settleDelay
    }

    public static let instructions = """
    You control an iPhone or iPad through Mirror Howl. The Mac receives the device's screen live and drives it through iOS 27's developer services (fast touch).
    Always look before and after you act: call screenshot before every action and again after it, and check that the screen changed the way you expected. Tool output is not proof that something happened; the screenshot is.
    Coordinates are device points (not pixels), origin at the top left of the screen as it is currently held. get_device_info gives the size in points.
    get_ui_tree lists the text on the screen (read with text recognition) with frames and centres in points; tap_element taps a text by its words. Icons and pictures without text are not listed: tap those by position from a screenshot, converting with points = pixels * (width in points / screenshot width).
    If no screen picture is available, call start_screen_share: it starts sharing with no touch on the device. If the device is locked, ask the user to unlock it; never try to type a passcode.
    Camera privacy: call camera_frame (and start_camera) only when the user asked you to look at or use the camera. Never look through the camera on your own.
    Use wait after launching apps or when content is loading. Type into a field only after tapping it, and check with a screenshot that it has focus.
    If a tool says control needs fast touch, tell the user the exact step it names (pair with a cable once and tap Trust, turn on Developer Mode, update to iOS or iPadOS 27); the Mac app's Set Up Fast Touch checklist shows the same steps. Screenshots and get_ui_tree still work meanwhile.
    With more than one device connected, pass device_id from list_devices. get_device_info says whether it is an iPhone or an iPad.
    """

    public var tools: [MCPTool] { Self.toolList }

    static let toolList: [MCPTool] = {
        func s(_ d: String) -> JSONValue { ["type": "string", "description": .string(d)] }
        func n(_ d: String) -> JSONValue { ["type": "number", "description": .string(d)] }
        func o(_ p: [String: JSONValue], _ r: [String] = []) -> JSONValue {
            var props = p
            props["device_id"] = s("Device id from list_devices. Optional when one device is connected.")
            return ["type": "object", "properties": .object(props), "required": .array(r.map { .string($0) })]
        }
        return [
            MCPTool(name: "list_devices", description: "List the iPhones and iPads connected to this Mac, with their id, screen size and whether the screen, camera and control are live.",
                    inputSchema: ["type": "object", "properties": [:], "required": []]),
            MCPTool(name: "get_device_info", description: "Details of one device: family (iphone or ipad), model, system version, screen size in points and pixels, orientation, lock state, whether control is ready, and its sound on the Mac (sound.on, sound.live, sound.volume).", inputSchema: o([:])),
            MCPTool(name: "screenshot", description: "PNG of the device screen as it is right now (latest mirrored frame, upright). Call it before and after every action.",
                    inputSchema: o(["max_width": n("Scale the image down to at most this many pixels wide. Default 1024.")])),
            MCPTool(name: "camera_frame", description: "JPEG of the latest frame from the device camera (only when the camera stream is on). Use it only when the user asked for the camera.",
                    inputSchema: o(["max_width": n("Scale the image down to at most this many pixels wide. Default 1024.")])),
            MCPTool(name: "get_ui_tree", description: "The text on the screen, read with text recognition from the newest screen picture: each line with its frame and centre in device points, top to bottom. Use the centres with tap. Icons and pictures without text are not listed.",
                    inputSchema: o(["max_elements": n("Limit the list. Default 400.")])),
            MCPTool(name: "tap", description: "Tap at a point (device points).", inputSchema: o(["x": n("x in points"), "y": n("y in points")], ["x", "y"])),
            MCPTool(name: "double_tap", description: "Double tap at a point (device points).", inputSchema: o(["x": n("x in points"), "y": n("y in points")], ["x", "y"])),
            MCPTool(name: "long_press", description: "Press and hold at a point (device points).",
                    inputSchema: o(["x": n("x in points"), "y": n("y in points"), "duration_ms": n("How long to hold. Default 1000.")], ["x", "y"])),
            MCPTool(name: "swipe", description: "Drag a finger from one point to another (device points). Use it to scroll: to scroll down, swipe up.",
                    inputSchema: o(["from_x": n("start x"), "from_y": n("start y"), "to_x": n("end x"), "to_y": n("end y"),
                                    "duration_ms": n("How long the move takes. Default 300.")], ["from_x", "from_y", "to_x", "to_y"])),
            MCPTool(name: "type_text", description: "Type text into the focused field (tap the field first) as hardware key presses. Use \\n for Return. US keyboard characters only; for other text use set_clipboard, then press_shortcut v with [command].",
                    inputSchema: o(["text": s("Text to type")], ["text"])),
            MCPTool(name: "press_button", description: "Press a hardware button: home, volumeUp or volumeDown.",
                    inputSchema: o(["button": ["type": "string", "enum": ["home", "volumeUp", "volumeDown"], "description": "Button name"]], ["button"])),
            MCPTool(name: "launch_app", description: "Open an app by bundle id (for example com.apple.Preferences for Settings, com.apple.mobilesafari for Safari) or bring it to the front. On Android, pass the package name (for example com.android.settings, com.android.chrome).",
                    inputSchema: o(["bundle_id": s("Bundle identifier (Android: package name)")], ["bundle_id"])),
            MCPTool(name: "list_apps", description: "Apps installed on the device (name and bundle id), each marked running when it runs now.", inputSchema: o([:])),
            MCPTool(name: "tap_element", description: "Tap a text on the screen by its words (read with text recognition), without coordinates. Works for system alerts too. When no text matches (an icon-only button, for example) nothing is tapped and the reply has a screenshot: tap by position instead.",
                    inputSchema: o(["label": s("The text to tap"), "index": n("Which match to tap, from 0 (top to bottom). Default 0.")], ["label"])),
            MCPTool(name: "system_action", description: "System navigation without edge gestures: home (Home Screen), app_switcher, control_center, notification_center (best effort), spotlight (goes to the Home Screen, then opens Search), lock. Gestures adapt to the current orientation.",
                    inputSchema: o(["action": ["type": "string", "enum": .array(SystemAction.allCases.map { .string($0.rawValue) }), "description": "What to do"]], ["action"])),
            MCPTool(name: "get_orientation", description: "How the device is held: portrait, landscape_left, landscape_right or portrait_upside_down.", inputSchema: o([:])),
            MCPTool(name: "set_orientation", description: "Rotate the device (as if it were turned). The front app must support that orientation, and Rotation Lock must be off.",
                    inputSchema: o(["orientation": ["type": "string", "enum": .array(InterfaceOrientation.allCases.map { .string($0.toolName) }), "description": "Target orientation"]], ["orientation"])),
            MCPTool(name: "get_camera_capabilities", description: "What the device camera can do now (lenses, zoom, Cinematic blur, Center Stage, focus, exposure, light, resolution, frame rate, HDR, stabilization) and its current settings. Use only when the user asked about the camera.", inputSchema: o([:])),
            MCPTool(name: "set_camera", description: "Change the device camera. Pass only what to change. Unsupported options are skipped and listed. Use only when the user asked for it.",
                    inputSchema: o([
                        "lens": ["type": "string", "enum": .array(CameraLens.allCases.map { .string($0.rawValue) }), "description": "Which camera"],
                        "zoom": n("Zoom factor"), "cinematic": ["type": "boolean", "description": "Cinematic video (background blur)"],
                        "aperture": n("Simulated f-number for the blur (smaller is blurrier)"), "center_stage": ["type": "boolean", "description": "Center Stage (front camera)"],
                        "focus_x": n("Focus point x, 0...1"), "focus_y": n("Focus point y, 0...1"), "exposure_bias": n("Exposure compensation in EV"),
                        "lock_focus_exposure": ["type": "boolean", "description": "Lock focus and exposure"], "lock_white_balance": ["type": "boolean", "description": "Lock white balance"],
                        "torch": n("Light level 0...1 (0 is off)"),
                        "resolution": ["type": "string", "enum": .array(CameraResolution.allCases.map { .string($0.rawValue) }), "description": "Resolution"],
                        "frame_rate": n("30 or 60"), "hdr": ["type": "boolean", "description": "HDR video"], "stabilization": s("off, standard, cinematic..."),
                        "show_video_effects": ["type": "boolean", "description": "Open iOS Video Effects (Portrait, Studio Light, Reactions, Background) on the device"],
                        "exposure_mode": s("auto or manual"), "iso": n("ISO (manual exposure)"), "shutter": n("Shutter in seconds, e.g. 0.01 for 1/100 (manual exposure)"),
                        "focus_mode": s("auto or manual"), "lens_position": n("Manual focus, 0 near to 1 far"),
                        "white_balance": s("auto, manual, daylight, cloudy, tungsten, fluorescent or grayWorld"),
                        "temperature": n("White balance in Kelvin (manual)"), "tint": n("White balance tint (manual)"),
                        "color_space": s("sRGB, P3, HLG or appleLog (when the camera offers it)"),
                    ])),
            MCPTool(name: "press_shortcut", description: "Press a hardware-keyboard shortcut on the device, e.g. key v with modifiers [command] to paste, h with [command] for Home. Apps may ignore some; prefer system_action for navigation.",
                    inputSchema: o(["key": s("A single key, e.g. h, or a name: return, tab, space, escape, delete, up, down, left, right"),
                                    "modifiers": ["type": "array", "items": ["type": "string", "enum": ["command", "shift", "option", "control"]], "description": "Modifier keys"]], ["key"])),
            MCPTool(name: "start_screen_share", description: "Start sharing the device screen with no touch on the device: opens the Mirror Howl app and its broadcast sheet, taps Start Sharing, waits for the picture, then goes back to the previous app.", inputSchema: o([:])),
            MCPTool(name: "stop_screen_share", description: "Stop sharing the device screen.", inputSchema: o([:])),
            MCPTool(name: "start_camera", description: "Turn on the device camera stream (the Mirror Howl app must be open). Then use camera_frame.",
                    inputSchema: o(["position": ["type": "string", "enum": ["front", "back"], "description": "Which camera. Default front."]])),
            MCPTool(name: "stop_camera", description: "Turn off the device camera stream.", inputSchema: o([:])),
            MCPTool(name: "get_clipboard", description: "Plain text on the device's clipboard.", inputSchema: o([:])),
            MCPTool(name: "set_clipboard", description: "Put plain text on the device's clipboard.", inputSchema: o(["text": s("Text to copy")], ["text"])),
            MCPTool(name: "send_file_to_ipad", description: "Send a file to the device's Mirror Howl app; it is saved in Files, On My iPhone or On My iPad, Mirror Howl, Received (Android: Download/Mirror Howl, also listed under Received in the app). Give a path the Mac app can read, or name plus content_base64 for small files. The Mac opens the app if it is not connected. Max 2 GB.",
                    inputSchema: o(["path": s("Path of the file on this Mac"), "name": s("File name when sending content_base64"),
                                    "content_base64": s("File bytes, base64. For small files (up to 20 MB).")])),
            MCPTool(name: "list_received_files", description: "Files the device sent to this Mac (saved in ~/Downloads/Mirror Howl), newest first.",
                    inputSchema: ["type": "object", "properties": [:], "required": []]),
            MCPTool(name: "start_recording", description: "Start recording the device screen to a movie in ~/Movies/Mirror Howl. mode clean: the screen only at full quality, no re-encoding (.mov). mode demo: inside the device frame with taps shown (.mp4). Stop it with stop_recording.",
                    inputSchema: o(["mode": ["type": "string", "enum": ["clean", "demo"], "description": "clean or demo. Default: the Mac app's setting."],
                                    "sound": ["type": "boolean", "description": "Record the device's sound. Default: the Mac app's setting."]])),
            MCPTool(name: "stop_recording", description: "Stop recording the device screen; returns the file path and duration.", inputSchema: o([:])),
            MCPTool(name: "set_device_sound", description: "Play the device's sound (videos, music, games) live on the Mac while its screen is shared, or stop it, and set its volume on the Mac. The Mac's own volume and output are never changed. Returns the sound state.",
                    inputSchema: o(["on": ["type": "boolean", "description": "true: play the device's sound on the Mac; false: mute it (the device stops sending sound)."],
                                    "volume": n("Volume of this device's sound on the Mac, 0 to 1.")])),
            MCPTool(name: "wait", description: "Wait before the next step, for animations or loading. Max 10000 ms.",
                    inputSchema: ["type": "object", "properties": ["ms": ["type": "number", "description": "Milliseconds to wait"]], "required": ["ms"]]),
        ]
    }()

    public func call(_ name: String, arguments a: [String: JSONValue]) async -> ToolResult {
        let deviceId = a["device_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        func num(_ key: String) throws -> Double {
            guard let v = a[key]?.doubleValue, v.isFinite else { throw HubError("Missing number argument \(key).") }
            return v
        }
        do {
            switch name {
            case "list_devices":
                let devices = await hub.listDevices()
                if devices.isEmpty { return .text("No device is connected. On the iPhone or iPad, open Mirror Howl and pair with this Mac.") }
                return .text(JSONValue.from(devices).encodedString(pretty: true))

            case "get_device_info":
                let devices = await hub.listDevices()
                guard !devices.isEmpty else { throw HubError.noDevice }
                let device: DeviceSummary
                if let deviceId {
                    guard let d = devices.first(where: { $0.id == deviceId }) else { throw HubError.unknownDevice(deviceId) }
                    device = d
                } else {
                    guard devices.count == 1 else { throw HubError("\(devices.count) devices are connected. Pass device_id (from list_devices).") }
                    device = devices[0]
                }
                return .text(JSONValue.from(device).encodedString(pretty: true))

            case "screenshot":
                let shot = try await hub.screenshot(deviceId: deviceId, maxWidth: a["max_width"]?.intValue ?? 1024)
                return ToolResult([.image(shot.png, mimeType: "image/png"), .text(shot.sourceText)])

            case "camera_frame":
                let jpeg = try await hub.cameraFrame(deviceId: deviceId, maxWidth: a["max_width"]?.intValue ?? 1024)
                return ToolResult([.image(jpeg, mimeType: "image/jpeg")])

            case "list_received_files":
                let files = await hub.receivedFiles()
                if files.isEmpty { return .text("No files received yet. On the device, use Send Files to Mac or Send Photos to Mac.") }
                return .text(JSONValue.from(files).encodedString(pretty: true))

            case "start_screen_share":
                return .text(try await hub.startScreenShare(deviceId: deviceId))

            case "stop_screen_share":
                return .text(try await hub.stopScreenShare(deviceId: deviceId))

            case "start_camera", "stop_camera":
                let position = a["position"]?.stringValue.flatMap(CameraPosition.init(rawValue:))
                if name == "start_camera", a["position"] != nil, position == nil { throw HubError("position must be front or back.") }
                return .text(try await hub.setCamera(deviceId: deviceId, on: name == "start_camera", position: position))

            case "get_camera_capabilities":
                return .text(JSONValue.from(try await hub.cameraCapabilities(deviceId: deviceId)).encodedString(pretty: true))

            case "set_camera":
                let settings = Self.cameraSettings(from: a)
                guard !settings.isEmpty else { throw HubError("Pass at least one camera option to change.") }
                let caps = try await hub.setCameraSettings(deviceId: deviceId, settings: settings)
                var text = JSONValue.from(caps).encodedString(pretty: true)
                if let error = caps.error { text = error + "\n" + text }
                return ToolResult([.text(text)], isError: caps.error != nil)

            case "send_file_to_ipad":
                let path = a["path"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                var data: Data?
                if let b64 = a["content_base64"]?.stringValue, !b64.isEmpty {
                    guard b64.count <= 28_000_000, let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
                        throw HubError("content_base64 is not valid base64 or is over 20 MB. Put large files in ~/Downloads and pass path.")
                    }
                    data = d
                }
                guard path != nil || data != nil else { throw HubError("Pass path, or name and content_base64.") }
                if data != nil, (a["name"]?.stringValue ?? "").isEmpty { throw HubError("Pass name with content_base64.") }
                return .text(try await hub.sendFile(deviceId: deviceId, path: path, name: a["name"]?.stringValue, data: data))

            case "start_recording":
                let mode = a["mode"]?.stringValue.flatMap(RecordingMode.init(rawValue:))
                if a["mode"] != nil, mode == nil { throw HubError("mode must be clean or demo.") }
                let info = try await hub.startRecording(deviceId: deviceId, mode: mode, sound: a["sound"]?.boolValue)
                return .text(JSONValue.from(info).encodedString(pretty: true))

            case "stop_recording":
                let info = try await hub.stopRecording(deviceId: deviceId)
                return .text(JSONValue.from(info).encodedString(pretty: true))

            case "set_device_sound":
                let on = a["on"]?.boolValue
                let volume = a["volume"]?.doubleValue
                guard on != nil || volume != nil else { throw HubError("Pass on (true or false), volume (0 to 1), or both.") }
                if let volume, !(0...1).contains(volume) { throw HubError("volume must be between 0 and 1.") }
                let info = try await hub.setDeviceSound(deviceId: deviceId, on: on, volume: volume)
                return .text(JSONValue.from(info).encodedString(pretty: true))

            case "wait":
                let ms = min(max(a["ms"]?.doubleValue ?? 500, 0), 10_000)
                try? await Task.sleep(for: .milliseconds(Int(ms)))
                return .text("Waited \(Int(ms)) ms.")

            default:
                break
            }

            let control = try await hub.control(deviceId: deviceId)
            switch name {
            case "get_ui_tree":
                let read = try await readScreen(deviceId: deviceId, control: control)
                return .text(ScreenText.render(read.items, maxElements: a["max_elements"]?.intValue ?? 400))
            case "tap_element":
                guard let label = a["label"]?.stringValue, !label.trimmingCharacters(in: .whitespaces).isEmpty else { throw HubError("Missing label.") }
                let index = max(0, a["index"]?.intValue ?? 0)
                let read = try await readScreen(deviceId: deviceId, control: control)
                let matches = ScreenText.find(label, in: read.items)
                guard index < matches.count else {
                    // Icon-only buttons and missing labels: hand the agent the picture so it can tap by position.
                    let size = await control.screenSize()
                    let note = matches.isEmpty
                        ? "Nothing tapped: no text on the screen matches \"\(label)\". Here is the screen; find the target and tap it by position (points = pixels * \(fmt(size.width)) / image width)."
                        : "Nothing tapped: only \(matches.count) texts match \"\(label)\"; index \(index) is out of range. Here is the screen; tap by position (points = pixels * \(fmt(size.width)) / image width)."
                    let png = await Task.detached { FrameImageEncoder.scaledPNG(read.png, maxWidth: 1024) }.value ?? read.png
                    return ToolResult([.image(png, mimeType: "image/png"), .text(note)])
                }
                let e = matches[index]
                try await control.tap(x: e.centerX, y: e.centerY)
                return await done("Tapped \"\(e.text)\" at (\(fmt(e.centerX)), \(fmt(e.centerY))).", via: control)
            case "system_action":
                guard let raw = a["action"]?.stringValue, let action = SystemAction(rawValue: raw) else {
                    throw HubError("action must be one of: \(SystemAction.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                let family = await hub.deviceFamily(deviceId: deviceId)
                return await done(try await SystemGestures.perform(action, control: control, family: family, tuning: await hub.gestureTuning()), via: control)
            case "get_orientation":
                return .text(try await control.orientation().toolName)
            case "set_orientation":
                guard let raw = a["orientation"]?.stringValue, let o = InterfaceOrientation(toolName: raw) else {
                    throw HubError("orientation must be portrait, landscape_left, landscape_right or portrait_upside_down.")
                }
                let outcome = try await control.rotate(to: o)
                switch outcome {
                case .rotated, .unchanged: return await done(outcome.message, via: control)
                default: return .error(outcome.message(device: await hub.deviceFamily(deviceId: deviceId).name))
                }
            case "press_shortcut":
                guard let key = a["key"]?.stringValue, !key.isEmpty else { throw HubError("Missing key.") }
                var mods: [KeyModifier] = []
                for m in a["modifiers"]?.arrayValue ?? [] {
                    guard let raw = m.stringValue, let mod = KeyModifier(rawValue: raw) else { throw HubError("modifiers can be command, shift, option, control.") }
                    mods.append(mod)
                }
                try await control.pressShortcut(key: key, modifiers: mods)
                return await done("Pressed \((mods.map(\.rawValue) + [key]).joined(separator: "+")).", via: control)
            case "get_clipboard":
                let text = try await control.clipboardText() ?? ""
                return .text(text.isEmpty ? "The device clipboard has no text." : text)
            case "set_clipboard":
                guard let text = a["text"]?.stringValue else { throw HubError("Missing text.") }
                try await control.setClipboardText(text)
                return .text("Copied \(text.count) characters to the device clipboard.")
            case "tap":
                let x = try num("x"), y = try num("y")
                try await control.tap(x: x, y: y)
                return await done("Tapped at (\(fmt(x)), \(fmt(y))).", via: control)
            case "double_tap":
                let x = try num("x"), y = try num("y")
                try await control.doubleTap(x: x, y: y)
                return await done("Double tapped at (\(fmt(x)), \(fmt(y))).", via: control)
            case "long_press":
                let x = try num("x"), y = try num("y")
                let ms = min(max(a["duration_ms"]?.doubleValue ?? 1000, 100), 10_000)
                try await control.longPress(x: x, y: y, seconds: ms / 1000)
                return await done("Held at (\(fmt(x)), \(fmt(y))) for \(Int(ms)) ms.", via: control)
            case "swipe":
                let fx = try num("from_x"), fy = try num("from_y"), tx = try num("to_x"), ty = try num("to_y")
                let ms = min(max(a["duration_ms"]?.doubleValue ?? 300, 50), 5_000)
                try await control.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, seconds: ms / 1000)
                return await done("Swiped from (\(fmt(fx)), \(fmt(fy))) to (\(fmt(tx)), \(fmt(ty))) in \(Int(ms)) ms.", via: control)
            case "type_text":
                guard let text = a["text"]?.stringValue, !text.isEmpty else { throw HubError("Missing text.") }
                try await control.typeText(text)
                return await done("Typed \(text.count) characters.", via: control)
            case "press_button":
                guard let raw = a["button"]?.stringValue, let button = DeviceButton(rawValue: raw) else {
                    throw HubError("button must be home, volumeUp or volumeDown.")
                }
                try await control.press(button)
                return await done("Pressed \(button.rawValue).", via: control)
            case "launch_app":
                guard let id = a["bundle_id"]?.stringValue, !id.isEmpty else { throw HubError("Missing bundle_id.") }
                try await control.launchApp(bundleId: id)
                return .text("Opened \(id). Take a screenshot to check the result.")
            case "list_apps":
                return .text(JSONValue.from(try await control.installedApps()).encodedString(pretty: true))
            default:
                return .error("Unknown tool \(name).")
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }

    /// MCP arguments to camera settings.
    static func cameraSettings(from a: [String: JSONValue]) -> CameraSettings {
        var s = CameraSettings()
        s.lens = a["lens"]?.stringValue.flatMap(CameraLens.init(rawValue:))
        s.zoom = a["zoom"]?.doubleValue
        s.cinematic = a["cinematic"]?.boolValue
        s.aperture = a["aperture"]?.doubleValue
        s.centerStage = a["center_stage"]?.boolValue
        if let x = a["focus_x"]?.doubleValue, let y = a["focus_y"]?.doubleValue {
            s.focusPoint = .init(x: x, y: y)
            s.exposurePoint = .init(x: x, y: y)
        }
        s.exposureBias = a["exposure_bias"]?.doubleValue
        s.lockFocusExposure = a["lock_focus_exposure"]?.boolValue
        s.lockWhiteBalance = a["lock_white_balance"]?.boolValue
        s.torchLevel = a["torch"]?.doubleValue
        s.resolution = a["resolution"]?.stringValue.flatMap(CameraResolution.init(rawValue:))
        s.frameRate = a["frame_rate"]?.intValue
        s.hdr = a["hdr"]?.boolValue
        s.stabilization = a["stabilization"]?.stringValue
        s.showVideoEffects = a["show_video_effects"]?.boolValue
        s.exposureMode = a["exposure_mode"]?.stringValue
        s.iso = a["iso"]?.doubleValue
        s.shutter = a["shutter"]?.doubleValue
        s.focusMode = a["focus_mode"]?.stringValue
        s.lensPosition = a["lens_position"]?.doubleValue
        s.whiteBalance = a["white_balance"]?.stringValue
        s.temperature = a["temperature"]?.doubleValue
        s.tint = a["tint"]?.doubleValue
        s.colorSpace = a["color_space"]?.stringValue
        return s
    }

    /// The newest screen picture at full size and the text on it.
    private func readScreen(deviceId: String?, control: DeviceControl) async throws -> (png: Data, items: [ScreenTextItem]) {
        // Android: the real elements from its accessibility tree (no picture needed); iPhone and iPad: text recognition.
        if let items = try await control.accessibilityItems() {
            return ((try? await hub.screenshot(deviceId: deviceId, maxWidth: nil))?.png ?? Data(), items)
        }
        let shot = try await hub.screenshot(deviceId: deviceId, maxWidth: nil)
        return (shot.png, try await ScreenText.recognize(image: shot.png, screen: await control.screenSize()))
    }

    private func done(_ message: String, via control: DeviceControl) async -> ToolResult {
        if settleDelay > .zero { try? await Task.sleep(for: settleDelay) }
        return .text(message + " (via \(await control.inputPathName())) Take a screenshot to check the result.")
    }

    private func fmt(_ v: Double) -> String { v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v) }
}
