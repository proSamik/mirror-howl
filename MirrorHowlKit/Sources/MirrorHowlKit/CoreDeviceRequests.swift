import Foundation

/// The other CoreDevice services the Mac uses besides HID, over the same tunnel and RemoteXPC: launching and listing
/// apps, screenshots, the device's orientation and rotation, the clipboard, the lock state, and SpringBoard's interface
/// orientation (a lockdown service, plists over TCP). Learned from pymobiledevice3 (GPL-3.0): remote/core_device/
/// app_service.py, core_device_service.py, screen_capture_service.py, device_info.py, orientation_service.py,
/// pasteboard_service.py, services/notification_proxy.py and services/springboard.py. The tests compare the requests
/// byte for byte with what pymobiledevice3 sends.
extension CoreDeviceProtocol {
    public static let appService = "com.apple.coredevice.appservice"
    public static let screenCaptureService = "com.apple.coredevice.screencaptureservice"
    public static let deviceInfoService = "com.apple.coredevice.deviceinfo"
    public static let deviceControlService = "com.apple.coredevice.devicecontrol"
    public static let pasteboardService = "com.apple.coredevice.pasteboardservice"
    public static let notificationProxyService = "com.apple.mobile.notification_proxy.remote"
    public static let springBoardService = "com.apple.springboardservices.shim.remote"

    // MARK: CoreDevice actions (appservice, screencaptureservice, deviceinfo)

    /// The client version pymobiledevice3 announces; the device checks only that it is there.
    static let coreDeviceVersion: XPCValue = .dictionary([
        ("components", .array([.uint64(629), .uint64(3)])),
        ("originalComponentsCount", .int64(2)),
        ("stringValue", .string("629.3")),
    ])

    /// A CoreDevice action request. The ids only tell invocations apart; they are lower-case like Python's str(uuid).
    public static func invoke(feature: String, input: XPCValue, action: String? = nil,
                              device: UUID = UUID(), invocation: UUID = UUID()) -> XPCValue {
        var entries: [(String, XPCValue)] = [
            ("CoreDevice.CoreDeviceDDIProtocolVersion", .int64(2)),
            ("CoreDevice.coreDeviceVersion", coreDeviceVersion),
            ("CoreDevice.deviceIdentifier", .string(device.uuidString.lowercased())),
            ("CoreDevice.input", input),
            ("CoreDevice.invocationIdentifier", .string(invocation.uuidString.lowercased())),
            ("CoreDevice.featureIdentifier", .string(feature)),
            ("CoreDevice.action", .dictionary([])),
        ]
        if let action { entries.append(("CoreDevice.actionIdentifier", .string(action))) }
        return .dictionary(entries)
    }

    /// A streaming action: the answers come as several messages (see `streamEvent`).
    public static func streamInvoke(feature: String, input: XPCValue, sideChannel: UUID = UUID(),
                                    device: UUID = UUID(), invocation: UUID = UUID()) -> XPCValue {
        .dictionary([
            ("CoreDevice.CoreDeviceDDIProtocolVersion", .int64(2)),
            ("CoreDevice.coreDeviceVersion", coreDeviceVersion),
            ("CoreDevice.deviceIdentifier", .string(device.uuidString.lowercased())),
            ("CoreDevice.featureIdentifier", .string(feature)),
            ("CoreDevice.action", .dictionary([])),
            ("CoreDevice.input", .dictionary([
                ("actualInput", input),
                ("streamProxy", .dictionary([("sideChannel", .uuid(sideChannel))])),
            ])),
            ("CoreDevice.invocationIdentifier", .string(invocation.uuidString.lowercased())),
        ])
    }

    /// The action's output, or the device's own explanation of why it failed.
    public static func output(_ reply: XPCValue) throws -> XPCValue {
        if let output = reply["CoreDevice.output"] { return output }
        throw failure(reply["CoreDevice.error"], fallback: "The device refused the request.")
    }

    static func failure(_ error: XPCValue?, fallback: String) -> HubError {
        let info = error?["userInfo"]
        let text = info?["NSLocalizedDescription"]?.stringValue ?? info?["NSDebugDescription"]?.stringValue
        return HubError(text.map { "The device said: \($0)" } ?? fallback)
    }

    public enum StreamEvent: Equatable, Sendable {
        case elements([XPCValue])
        case finished
    }

    /// One message of a streaming answer: a batch of elements, or the end.
    public static func streamEvent(_ reply: XPCValue) throws -> StreamEvent {
        guard let status = reply["CoreDevice.XPCMessageKey.sideChannelStatus"] else {
            throw failure(reply["CoreDevice.error"], fallback: "The device sent an unexpected answer.")
        }
        if let error = status["receivedError"] { throw failure(error, fallback: "The device stopped the list.") }
        if status["finishStreaming"] != nil { return .finished }
        return .elements(status["pushing"]?["elements"]?.arrayValue ?? [])
    }

    // MARK: App service

    public static let launchFeature = "com.apple.coredevice.feature.launchapplication"
    public static let listProcessesFeature = "com.apple.coredevice.feature.listprocesses"
    /// Newer developer disk images answer only the streaming app list (the plain one never replies).
    public static let streamAppListFeature = "com.apple.coredevice.feature.streamapplist"

    /// plistlib.dumps({}): the platform options the device expects, empty.
    static let emptyPlist = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict/>
    </plist>

    """.utf8)

    /// Opens an app, or brings it to the front when it already runs (it is not restarted).
    public static func launchInput(bundleId: String) -> XPCValue {
        .dictionary([
            ("applicationSpecifier", .dictionary([("bundleIdentifier", .dictionary([("_0", .string(bundleId))]))])),
            ("options", .dictionary([
                ("arguments", .array([])),
                ("environmentVariables", .dictionary([])),
                ("standardIOUsesPseudoterminals", .bool(true)),
                ("startStopped", .bool(false)),
                ("terminateExisting", .bool(false)),
                ("user", .dictionary([("shortName", .string("mobile"))])),
                ("platformSpecificOptions", .data(emptyPlist)),
            ])),
            ("standardIOIdentifiers", .dictionary([])),
        ])
    }

    public static let appListInput: XPCValue = .dictionary([
        ("includeAppClips", .bool(true)),
        ("includeRemovableApps", .bool(true)),
        ("includeHiddenApps", .bool(true)),
        ("includeInternalApps", .bool(true)),
        ("includeDefaultApps", .bool(true)),
        ("requireContainerAccess", .bool(false)),
        ("includeAppGroupIdentifiers", .bool(false)),
        ("includeContainerPaths", .bool(false)),
    ])

    /// Visible apps (not hidden, not App Clips) by name, each marked running when one of `processes` (the
    /// listprocesses output) runs from inside its bundle.
    public static func installedApps(_ elements: [XPCValue], processes: XPCValue?) -> [InstalledApp] {
        func trimmed(_ path: String) -> String { path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path }
        let running: [String] = (processes?["processTokens"]?.arrayValue ?? []).compactMap {
            guard let raw = $0["executableURL"]?["relative"]?.stringValue else { return nil }
            return URL(string: raw).map { trimmed($0.path) }
        }
        return elements.compactMap { e -> InstalledApp? in
            guard let id = e["bundleIdentifier"]?.stringValue, e["isHidden"]?.boolValue != true, e["isAppClip"]?.boolValue != true else { return nil }
            let path = trimmed(e["path"]?.stringValue ?? "")
            let isRunning = !path.isEmpty && running.contains { $0.hasPrefix(path + "/") }
            return InstalledApp(bundleId: id, name: e["name"]?.stringValue ?? id, running: isRunning)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Screenshots, display and rotation

    public static let screenshotFeature = "com.apple.coredevice.feature.capturescreenshot"
    public static let screenshotAction = "com.apple.coredevice.action.capturescreenshot"
    /// The primary display, as PNG (the only format the device offers).
    public static let screenshotInput: XPCValue = .dictionary([("displayUniqueID", .null), ("requestedFormat", .string("png"))])
    public static let displayInfoFeature = "com.apple.coredevice.feature.getdisplayinfo"

    public static func screenshotPNG(_ output: XPCValue) -> Data? {
        guard let data = output["image"]?.dataValue, !data.isEmpty else { return nil }
        return data
    }

    /// The device orientation from getdisplayinfo's output or a rotate answer. The non-flat orientation is the one
    /// the screen follows while the device lies flat.
    public static func deviceOrientation(_ value: XPCValue) -> DeviceOrientationState? {
        let o = value["orientation"] ?? value
        guard let locked = o["currentDeviceOrientationLocked"]?.boolValue else { return nil }
        let name = o["currentDeviceNonFlatOrientation"]?.stringValue ?? o["currentDeviceOrientation"]?.stringValue ?? ""
        return DeviceOrientationState(orientation: InterfaceOrientation(deviceOrientation: name), rotationLocked: locked)
    }

    /// Turns the device 90 degrees (as Xcode's Rotate buttons do); it turns even with Rotation Lock on.
    public static func rotateRequest(_ step: RotationStep) -> XPCValue {
        .dictionary([
            ("featureIdentifier", .string("com.apple.coredevice.feature.remote.devicecontrol.orientation")),
            ("messageType", .string("OrientationRequest")),
            ("payload", .dictionary([("rotate", .dictionary([("_0", .string(step.rawValue))]))])),
        ])
    }

    // MARK: Clipboard (pasteboardservice)

    static let textTypes = ["public.utf8-plain-text", "public.plain-text", "public.text"]

    /// Reads the clipboard with only each item's first type loaded: asking for every type can stall the device's
    /// pasteboard daemon for a minute (a copy from Notes), and the first type is the text of a plain copy.
    public static let pasteboardRead: XPCValue = .dictionary([
        ("command", .string("PULL")),
        ("pasteboardName", .string("general")),
        ("dataPolicy", .dictionary([("promiseSecondary", .dictionary([]))])),
    ])

    public static func pasteboardWrite(text: String) -> XPCValue {
        let bytes = Data(text.utf8)
        return .dictionary([
            ("command", .string("SET")),
            ("pasteboardName", .string("general")),
            ("items", .array([.dictionary([
                ("types", .array(textTypes.map { .string($0) })),
                ("data", .dictionary(textTypes.map { ($0, .dictionary([("data", .data(bytes))])) })),
            ])])),
            ("sourceMetadata", .null),
        ])
    }

    /// The first text the clipboard carries, or nil.
    public static func pasteboardText(_ reply: XPCValue) -> String? {
        let board = reply["pasteboard"] ?? reply
        for item in board["items"]?.arrayValue ?? [] {
            for type in textTypes {
                if let data = item["data"]?[type]?["data"]?.dataValue, !data.isEmpty, let s = String(data: data, encoding: .utf8) { return s }
            }
        }
        return nil
    }

    // MARK: Lock state (notification proxy)

    // Mac only: the Mac asks the device over the developer tunnel. Kept out of the iOS build because App Store review
    // rejects any iOS binary that names the lock-state notification (ITMS-90699), even though the app never listens to it.
    #if os(macOS)
    static let lockStateName = "com.apple.springboard.lockstate"

    /// SpringBoard publishes its lock state as a notification state; reading it needs iOS 27.2.
    public static let lockStateRequest: XPCValue = .dictionary([
        ("Command", .string("GetNotificationState")),
        ("Name", .string(lockStateName)),
    ])

    /// True when locked; nil when the message is about something else.
    public static func lockState(_ reply: XPCValue) throws -> Bool? {
        guard reply["Command"]?.stringValue == "RelayNotificationState", reply["Name"]?.stringValue == lockStateName else { return nil }
        if let status = reply["Status"]?.intValue, status != 0 { throw HubError("The device could not say whether it is locked (status \(status)). It needs iOS 27.2 or later.") }
        return (reply["State"]?.intValue ?? 0) != 0
    }
    #endif

    // MARK: SpringBoard (a lockdown service: XML plists with a 4-byte big-endian length, over the tunnel)

    /// The check-in every lockdown service over the tunnel starts with; the device answers twice (RSDCheckin, then
    /// StartService).
    public static let rsdCheckin: [String: String] = ["Label": "MirrorHowl", "ProtocolVersion": "2", "Request": "RSDCheckin"]
    public static let interfaceOrientationRequest: [String: String] = ["command": "getInterfaceOrientation"]

    public static func plistFrame(_ dict: [String: String]) throws -> Data {
        let body = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        var out = Data()
        out.appendBE(UInt32(body.count))
        return out + body
    }

    /// Takes one whole plist off the front of `buffer`, or returns nil until it has arrived.
    public static func nextPlist(_ buffer: inout Data) throws -> [String: Any]? {
        guard buffer.count >= 4 else { return nil }
        let b = [UInt8](buffer.prefix(4))
        let length = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
        guard length < 16 << 20 else { throw HubError("The device sent a plist of \(length) bytes.") }
        guard buffer.count >= 4 + length else { return nil }
        let body = buffer.subdata(in: buffer.startIndex + 4..<buffer.startIndex + 4 + length)
        buffer.removeFirst(4 + length)
        guard let dict = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            throw HubError("The device sent a plist that is not a dictionary.")
        }
        return dict
    }

    /// SpringBoard's answer to getInterfaceOrientation.
    public static func interfaceOrientation(_ reply: [String: Any]) -> InterfaceOrientation? {
        (reply["interfaceOrientation"] as? Int).flatMap(InterfaceOrientation.init(springBoard:))
    }
}

extension XPCValue {
    public var dataValue: Data? { if case .data(let d) = self { return d }; return nil }
    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
}
