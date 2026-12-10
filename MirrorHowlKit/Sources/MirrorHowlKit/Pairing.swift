import Foundation
import Security

/// Pairing: the Mac shows a 6-digit code, the iPad sends it once, the Mac answers with a long random token.
/// The iPad keeps the token and sends it in every `Hello`.
public enum Pairing {
    /// Random 6-digit code, zero padded ("042917").
    public static func makeCode() -> String {
        String(format: "%06d", Int(secureRandom(UInt32.self) % 1_000_000))
    }

    /// 32 random bytes as hex (64 characters).
    public static func makeToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Accepts "123 456", "123-456" and so on.
    public static func normalize(code: String) -> String {
        code.filter(\.isNumber)
    }

    private static func secureRandom<T: FixedWidthInteger>(_: T.Type) -> T {
        var value = T.zero
        let ok = withUnsafeMutableBytes(of: &value) { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        return ok == errSecSuccess ? value : T.random(in: T.min...T.max)
    }

    /// Compares two strings in constant time for equal lengths.
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in x.indices { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

/// A device the Mac has paired with.
public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: String { deviceId }
    public var deviceId: String
    public var name: String
    public var token: String
    public var pairedAt: Date

    public init(deviceId: String, name: String, token: String, pairedAt: Date = Date()) {
        self.deviceId = deviceId
        self.name = name
        self.token = token
        self.pairedAt = pairedAt
    }
}

/// The Mac's pairing state: the current code (if a pairing window is open) and the paired devices.
/// Pure value type so it is easy to test; the Mac app persists `devices`.
public struct PairingBook: Sendable, Equatable {
    public private(set) var devices: [PairedDevice]
    public private(set) var code: String?
    public private(set) var codeExpiry: Date?
    /// Wrong codes in the current window. The window closes after `maxAttempts`.
    public private(set) var failedAttempts = 0
    public var maxAttempts = 5
    /// The last window closed after `maxAttempts` wrong codes: only the user's New Code opens another.
    public private(set) var lockedOut = false

    public init(devices: [PairedDevice] = []) { self.devices = devices }

    /// Opens a pairing window with a fresh code.
    @discardableResult
    public mutating func openWindow(now: Date = Date(), lifetime: TimeInterval = 300, code: String = Pairing.makeCode()) -> String {
        self.code = code
        codeExpiry = now.addingTimeInterval(lifetime)
        failedAttempts = 0
        lockedOut = false
        return code
    }

    public mutating func closeWindow() { code = nil; codeExpiry = nil; failedAttempts = 0 }

    public enum PairOutcome: Equatable, Sendable { case paired(PairedDevice), rejected(String) }

    public mutating func pair(_ request: PairRequest, now: Date = Date(), token: String = Pairing.makeToken()) -> PairOutcome {
        guard let code, let codeExpiry, now < codeExpiry else {
            closeWindow()
            return .rejected("Pairing is not open. Click Pair new iPad on the Mac to get a code.")
        }
        guard Pairing.constantTimeEquals(Pairing.normalize(code: request.code), code) else {
            failedAttempts += 1
            if failedAttempts >= maxAttempts {
                closeWindow()
                lockedOut = true
                return .rejected("Too many wrong codes. Get a new code on the Mac.")
            }
            return .rejected("Wrong code. Check the 6 digits shown on the Mac.")
        }
        let device = PairedDevice(deviceId: request.deviceId, name: request.deviceName, token: token, pairedAt: now)
        add(device)
        closeWindow()
        return .paired(device)
    }

    /// The paired device that matches this hello, if the token is right.
    public func authenticate(_ hello: Hello) -> PairedDevice? {
        devices.first { $0.deviceId == hello.deviceId && Pairing.constantTimeEquals($0.token, hello.token) }
    }

    /// Adds or replaces a paired device.
    public mutating func add(_ device: PairedDevice) {
        devices.removeAll { $0.deviceId == device.deviceId }
        devices.append(device)
    }

    public mutating func forget(deviceId: String) { devices.removeAll { $0.deviceId == deviceId } }
}
