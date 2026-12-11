import Foundation

/// JSON for editing other apps' config files: objects keep their key order and numbers keep their exact text, so a
/// file changes only where an entry is added or removed. Strict JSON: a file with comments (JSONC) is not read, and so
/// never rewritten.
public indirect enum ConfigJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    /// The number as written in the file.
    case number(String)
    case string(String)
    case array([ConfigJSON])
    case object([(String, ConfigJSON)])

    public static func == (a: ConfigJSON, b: ConfigJSON) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.number(let x), .number(let y)): return x == y
        case (.string(let x), .string(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.object(let x), .object(let y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }

    public subscript(key: String) -> ConfigJSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.first { $0.0 == key }?.1
    }

    public var objectPairs: [(String, ConfigJSON)]? { if case .object(let p) = self { return p }; return nil }
    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var arrayValue: [ConfigJSON]? { if case .array(let a) = self { return a }; return nil }

    /// Sets `key` (in place when present, else at the end). Only on objects.
    public mutating func set(_ key: String, _ value: ConfigJSON) {
        guard case .object(var pairs) = self else { return }
        if let i = pairs.firstIndex(where: { $0.0 == key }) { pairs[i].1 = value } else { pairs.append((key, value)) }
        self = .object(pairs)
    }

    public mutating func remove(_ key: String) {
        guard case .object(let pairs) = self else { return }
        self = .object(pairs.filter { $0.0 != key })
    }

    // MARK: Writing

    /// Pretty printed with two spaces, like most of these apps write it, and a final newline.
    public func pretty() -> String { write(indent: 0) + "\n" }

    /// On one line (for finding URLs and tokens in an entry).
    public func compact() -> String {
        switch self {
        case .array(let items): return "[" + items.map { $0.compact() }.joined(separator: ",") + "]"
        case .object(let pairs): return "{" + pairs.map { Self.quote($0.0) + ":" + $0.1.compact() }.joined(separator: ",") + "}"
        default: return write(indent: 0)
        }
    }

    private func write(indent: Int) -> String {
        let pad = String(repeating: "  ", count: indent + 1), end = String(repeating: "  ", count: indent)
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return n
        case .string(let s): return Self.quote(s)
        case .array(let items):
            if items.isEmpty { return "[]" }
            return "[\n" + items.map { pad + $0.write(indent: indent + 1) }.joined(separator: ",\n") + "\n" + end + "]"
        case .object(let pairs):
            if pairs.isEmpty { return "{}" }
            return "{\n" + pairs.map { pad + Self.quote($0.0) + ": " + $0.1.write(indent: indent + 1) }.joined(separator: ",\n") + "\n" + end + "}"
        }
    }

    public static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where u.value < 0x20: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        return out + "\""
    }

    // MARK: Reading

    public struct ParseError: Error, Equatable { public let offset: Int }

    public static func parse(_ text: String) throws -> ConfigJSON {
        var p = Parser(Array(text.unicodeScalars))
        p.skipSpace()
        let value = try p.value()
        p.skipSpace()
        guard p.atEnd else { throw ParseError(offset: p.i) }
        return value
    }

    private struct Parser {
        let s: [Unicode.Scalar]
        var i = 0
        init(_ s: [Unicode.Scalar]) { self.s = s }
        var atEnd: Bool { i >= s.count }

        mutating func skipSpace() {
            // A byte order mark at the start is allowed.
            if i == 0, !s.isEmpty, s[0] == "\u{FEFF}" { i = 1 }
            while i < s.count, [" ", "\n", "\r", "\t"].contains(s[i]) { i += 1 }
        }

        mutating func expect(_ word: String) throws {
            for c in word.unicodeScalars {
                guard i < s.count, s[i] == c else { throw ParseError(offset: i) }
                i += 1
            }
        }

        mutating func value() throws -> ConfigJSON {
            guard i < s.count else { throw ParseError(offset: i) }
            switch s[i] {
            case "{":
                i += 1
                var pairs: [(String, ConfigJSON)] = []
                skipSpace()
                if i < s.count, s[i] == "}" { i += 1; return .object(pairs) }
                while true {
                    skipSpace()
                    let key = try string()
                    skipSpace()
                    try expect(":")
                    skipSpace()
                    pairs.append((key, try value()))
                    skipSpace()
                    guard i < s.count else { throw ParseError(offset: i) }
                    if s[i] == "," { i += 1; continue }
                    if s[i] == "}" { i += 1; return .object(pairs) }
                    throw ParseError(offset: i)
                }
            case "[":
                i += 1
                var items: [ConfigJSON] = []
                skipSpace()
                if i < s.count, s[i] == "]" { i += 1; return .array(items) }
                while true {
                    skipSpace()
                    items.append(try value())
                    skipSpace()
                    guard i < s.count else { throw ParseError(offset: i) }
                    if s[i] == "," { i += 1; continue }
                    if s[i] == "]" { i += 1; return .array(items) }
                    throw ParseError(offset: i)
                }
            case "\"": return .string(try string())
            case "t": try expect("true"); return .bool(true)
            case "f": try expect("false"); return .bool(false)
            case "n": try expect("null"); return .null
            default: return .number(try number())
            }
        }

        mutating func number() throws -> String {
            let start = i
            if i < s.count, s[i] == "-" { i += 1 }
            var digits = 0
            while i < s.count, ("0"..."9").contains(s[i]) || [".", "e", "E", "+", "-"].contains(s[i]) { i += 1; digits += 1 }
            guard digits > 0 else { throw ParseError(offset: start) }
            let text = String(String.UnicodeScalarView(s[start..<i]))
            guard Double(text) != nil else { throw ParseError(offset: start) }
            return text
        }

        mutating func string() throws -> String {
            guard i < s.count, s[i] == "\"" else { throw ParseError(offset: i) }
            i += 1
            var out = String.UnicodeScalarView()
            while i < s.count {
                let c = s[i]
                i += 1
                if c == "\"" { return String(out) }
                if c == "\\" {
                    guard i < s.count else { break }
                    let e = s[i]
                    i += 1
                    switch e {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "/": out.append("/")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "u":
                        var code = try hex4()
                        if (0xD800...0xDBFF).contains(code), i + 1 < s.count, s[i] == "\\", s[i + 1] == "u" {
                            i += 2
                            let low = try hex4()
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        }
                        guard let scalar = Unicode.Scalar(code) else { throw ParseError(offset: i) }
                        out.append(scalar)
                    default: throw ParseError(offset: i)
                    }
                } else {
                    out.append(c)
                }
            }
            throw ParseError(offset: i)
        }

        mutating func hex4() throws -> UInt32 {
            guard i + 4 <= s.count, let v = UInt32(String(String.UnicodeScalarView(s[i..<(i + 4)])), radix: 16) else { throw ParseError(offset: i) }
            i += 4
            return v
        }
    }
}
