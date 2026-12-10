import Foundation

/// Names the user sees for devices, told apart when they collide: two devices both called "iPad" become
/// "iPad (iPad Pro 11-inch (M4))" and "iPad (iPad Air)"; with the same model too, a short piece of the device id
/// ("iPad (A1B2)"). A name the user gave on the Mac wins over the device's own.
public enum DeviceNames {
    public struct Entry: Sendable, Equatable {
        public var id: String
        /// The device's own name ("iPad").
        public var name: String
        /// Model identifier ("iPad16,3"), empty when unknown.
        public var model: String
        /// The name the user gave it on the Mac, if any.
        public var custom: String?

        public init(id: String, name: String, model: String, custom: String? = nil) {
            self.id = id
            self.name = name
            self.model = model
            self.custom = custom
        }

        var base: String { custom.flatMap { $0.isEmpty ? nil : $0 } ?? name }
    }

    /// Display name per id.
    public static func display(_ entries: [Entry]) -> [String: String] {
        var out: [String: String] = [:]
        for group in Dictionary(grouping: entries, by: { $0.base.lowercased() }).values {
            guard group.count > 1 else { out[group[0].id] = group[0].base; continue }
            let models = Dictionary(grouping: group, by: \.model)
            for e in group {
                let label = (models[e.model]?.count == 1 && !e.model.isEmpty) ? marketingName(e.model) : shortId(e.id)
                out[e.id] = "\(e.base) (\(label))"
            }
        }
        return out
    }

    /// "A1B2": the first 4 letters or digits of a device id, upper case.
    public static func shortId(_ id: String) -> String {
        String(id.filter { $0.isLetter || $0.isNumber }.prefix(4)).uppercased()
    }

    /// "iPad Pro 11-inch (M4)" for "iPad16,3"; the identifier itself when not in the table.
    public static func marketingName(_ model: String) -> String { marketing[model] ?? model }

    /// Recent models; anything else shows its identifier.
    private static let marketing: [String: String] = [
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus", "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,5": "iPhone 16e", "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air",
        "iPad16,3": "iPad Pro 11-inch (M4)", "iPad16,4": "iPad Pro 11-inch (M4)", "iPad16,5": "iPad Pro 13-inch (M4)",
        "iPad16,6": "iPad Pro 13-inch (M4)", "iPad14,8": "iPad Air 11-inch (M2)", "iPad14,9": "iPad Air 11-inch (M2)",
        "iPad14,10": "iPad Air 13-inch (M2)", "iPad14,11": "iPad Air 13-inch (M2)", "iPad15,7": "iPad (A16)", "iPad15,8": "iPad (A16)",
        "iPad16,1": "iPad mini (A17 Pro)", "iPad16,2": "iPad mini (A17 Pro)", "iPad13,18": "iPad (10th generation)",
        "iPad13,19": "iPad (10th generation)",
    ]
}
