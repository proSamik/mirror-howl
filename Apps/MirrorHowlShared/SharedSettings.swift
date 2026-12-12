import Foundation
import Network
import MirrorHowlKit

/// Settings shared by the iPad app and its broadcast extension through the App Group.
/// The pairing token lives here so the extension can use it; the App Group container is private to the two.
struct SharedSettings: @unchecked Sendable {
    let defaults: UserDefaults

    /// The App Group this build is signed for. Normally Info.plist's MirrorAppGroup (group.$(BUNDLE_ID_PREFIX).mirrorhowl).
    /// A re-signed copy (AltStore, Sideloadly and similar sideloading tools) gets a new group id that Info.plist does not
    /// know, so the groups in this bundle's embedded.mobileprovision are tried next: the first one iOS gives a container
    /// for is the one the app and its extensions share.
    static let appGroup: String? = {
        let fromInfo = Bundle.main.object(forInfoDictionaryKey: "MirrorAppGroup") as? String
        let candidates = (fromInfo.map { [$0] } ?? []) + provisionedAppGroups().filter { $0 != fromInfo }
        let usable = candidates.first { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil }
        return usable ?? fromInfo
    }()

    /// App Groups listed in this bundle's embedded.mobileprovision (none in App Store and TestFlight builds).
    static func provisionedAppGroups() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil),
              let entitlements = (plist as? [String: Any])?["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups.filter { !$0.contains("*") }
    }

    init() {
        defaults = Self.appGroup.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    /// Stable id for this iPad, made once.
    var deviceId: String {
        if let id = defaults.string(forKey: "deviceId") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "deviceId")
        return id
    }

    var token: String? {
        get { defaults.string(forKey: "token") }
        nonmutating set { defaults.set(newValue, forKey: "token") }
    }

    /// Bonjour service name of the paired Mac.
    var macServiceName: String? {
        get { defaults.string(forKey: "macServiceName") }
        nonmutating set { defaults.set(newValue, forKey: "macServiceName") }
    }

    var macName: String? {
        get { defaults.string(forKey: "macName") }
        nonmutating set { defaults.set(newValue, forKey: "macName") }
    }

    /// Last resolved address of the Mac, used if Bonjour lookup fails.
    var macHost: String? {
        get { defaults.string(forKey: "macHost") }
        nonmutating set { defaults.set(newValue, forKey: "macHost") }
    }

    var macPort: Int {
        get { defaults.integer(forKey: "macPort") }
        nonmutating set { defaults.set(newValue, forKey: "macPort") }
    }

    /// Screen geometry written by the app (the extension cannot read UIScreen reliably).
    var screenPoints: CGSize {
        get { CGSize(width: defaults.double(forKey: "screenW"), height: defaults.double(forKey: "screenH")) }
        nonmutating set { defaults.set(newValue.width, forKey: "screenW"); defaults.set(newValue.height, forKey: "screenH") }
    }

    var screenScale: Double {
        get { max(1, defaults.double(forKey: "screenScale")) }
        nonmutating set { defaults.set(newValue, forKey: "screenScale") }
    }

    var deviceName: String {
        get { defaults.string(forKey: "deviceName") ?? family.name }
        nonmutating set { defaults.set(newValue, forKey: "deviceName") }
    }

    var deviceModel: String {
        get { defaults.string(forKey: "deviceModel") ?? family.name }
        nonmutating set { defaults.set(newValue, forKey: "deviceModel") }
    }

    var systemVersion: String {
        get { defaults.string(forKey: "systemVersion") ?? "" }
        nonmutating set { defaults.set(newValue, forKey: "systemVersion") }
    }

    /// Bundle id of the iPad app (the extension's own id ends in ".broadcast").
    var appBundleId: String? {
        get { defaults.string(forKey: "appBundleId") }
        nonmutating set { defaults.set(newValue, forKey: "appBundleId") }
    }

    /// iPhone or iPad, written by the app (the extension reads it).
    var family: DeviceFamily {
        get { defaults.string(forKey: "deviceFamily").flatMap(DeviceFamily.init(rawValue:)) ?? .ipad }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "deviceFamily") }
    }

    var systemName: String {
        get { defaults.string(forKey: "systemName") ?? (family == .iphone ? "iOS" : "iPadOS") }
        nonmutating set { defaults.set(newValue, forKey: "systemName") }
    }

    /// The screen's corner radius in points, read once by the app.
    var displayCornerRadius: Double? {
        get { let v = defaults.double(forKey: "displayCornerRadius"); return v > 0 ? v : nil }
        nonmutating set { defaults.set(newValue ?? 0, forKey: "displayCornerRadius") }
    }

    /// The Mac's Connection setting, remembered from the last connection (direct peer-to-peer by default).
    var connectionMode: ConnectionMode {
        get { defaults.string(forKey: "connectionMode").flatMap(ConnectionMode.init(rawValue:)) ?? .direct }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "connectionMode") }
    }

    var isPaired: Bool { token != nil && macServiceName != nil }

    /// Secrets for sending to and taking files from other paired devices directly, as the Mac last gave them (the whole
    /// list each time: a device missing from it was forgotten on the Mac). In the App Group for the share extension.
    var peerCredentials: [PeerCredential] {
        get { PeerCredentials.decode(defaults.data(forKey: "peerCredentials")).peers }
        nonmutating set { defaults.set(PeerCredentials(peers: newValue).encoded(), forKey: "peerCredentials") }
    }

    /// The broadcast extension is sharing the screen. Written by the extension, read by the app.
    var isBroadcasting: Bool {
        get { defaults.bool(forKey: "broadcasting") }
        nonmutating set { defaults.set(newValue, forKey: "broadcasting") }
    }

    func forgetMac() {
        for key in ["token", "macServiceName", "macName", "macHost", "macPort", "peerCredentials"] { defaults.removeObject(forKey: key) }
    }

    /// Where to connect: the Bonjour service if known, else the last address.
    func macEndpoints() -> [NWEndpoint] {
        var out: [NWEndpoint] = []
        if let name = macServiceName {
            out.append(.service(name: name, type: MirrorProtocol.bonjourType, domain: "local.", interface: nil))
        }
        if let host = macHost, macPort > 0, let port = NWEndpoint.Port(rawValue: UInt16(macPort)) {
            out.append(.hostPort(host: NWEndpoint.Host(host), port: port))
        }
        return out
    }

    func deviceInfo(pixelSize: CGSize?, orientation: DeviceOrientation) -> DeviceInfo {
        let points = screenPoints
        let scale = screenScale
        let pixels = pixelSize ?? CGSize(width: points.width * scale, height: points.height * scale)
        return DeviceInfo(deviceId: deviceId, name: deviceName, model: deviceModel, systemName: systemName, systemVersion: systemVersion,
                          screenWidthPoints: points.width, screenHeightPoints: points.height,
                          screenWidthPixels: Int(pixels.width), screenHeightPixels: Int(pixels.height),
                          scale: scale, orientation: orientation, appBundleId: appBundleId, deviceFamily: family, displayCornerRadius: displayCornerRadius)
    }
}

/// Darwin notifications between the app and its broadcast extension (separate processes): the extension says when
/// sharing started or ended, the app asks it to stop.
enum BroadcastSignal {
    private static var prefix: String { SharedSettings.appGroup ?? "mirrorhowl" }
    static var changed: String { prefix + ".broadcastChanged" }
    static var stop: String { prefix + ".stopBroadcast" }

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Calls `handler` (on any thread) for every post of `name`, as long as the returned observer is kept.
    static func observe(_ name: String, _ handler: @escaping @Sendable () -> Void) -> Observer {
        let o = Observer(handler)
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(o).toOpaque(),
                                        { _, observer, _, _, _ in
                                            guard let observer else { return }
                                            Unmanaged<Observer>.fromOpaque(observer).takeUnretainedValue().handler()
                                        }, name as CFString, nil, .deliverImmediately)
        return o
    }

    final class Observer: Sendable {
        let handler: @Sendable () -> Void
        init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
        deinit { CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque()) }
    }
}
