import Foundation

/// A parsed JSON value. Objects never hold duplicate keys and integers are exact.
enum AIJSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(String)
    case string(String)
    case array([AIJSONValue])
    case object([String: AIJSONValue])

    var objectValue: [String: AIJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var integerValue: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }

    var exactIntegralValue: Int64? {
        if let integerValue { return integerValue }
        guard case .number(let spelling) = self else { return nil }
        let parts = spelling.split(omittingEmptySubsequences: false) { $0 == "e" || $0 == "E" }
        let mantissa = parts[0]
        let unsigned = mantissa.first == "-" ? mantissa.dropFirst() : mantissa
        let decimals = unsigned.split(separator: ".", omittingEmptySubsequences: false)
        let digits = decimals.joined().drop(while: { $0 == "0" })
        guard !digits.isEmpty else { return 0 }
        let fractional = decimals.count == 2 ? decimals[1].count : 0
        guard let exponent = parts.count == 2 ? Int(parts[1]) : 0 else { return nil }
        let (scale, overflow) = exponent.subtractingReportingOverflow(fractional)
        guard !overflow, scale >= -digits.count, scale <= 19 else { return nil }
        let magnitude: String
        if scale < 0 {
            guard digits.suffix(-scale).allSatisfy({ $0 == "0" }) else { return nil }
            magnitude = String(digits.dropLast(-scale))
        } else {
            guard digits.count <= 19 - scale else { return nil }
            magnitude = String(digits) + String(repeating: "0", count: scale)
        }
        return Int64((mantissa.first == "-" ? "-" : "") + magnitude)
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [AIJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}

extension AIJSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral,
    ExpressibleByNilLiteral
{
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .integer(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: AIJSONValue...) { self = .array(elements) }
    init(nilLiteral: ()) { self = .null }
    init(dictionaryLiteral elements: (String, AIJSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

enum AIJSONError: Error, Sendable, Equatable {
    case invalidUTF8
    case syntax
    case tooDeep
    case duplicateKey
    case trailingContent
}

/// Strict RFC 8259 parser over one UTF-8 message.
enum AIJSONParser {
    static let maxDepth = 32

    static func parse(_ data: Data) throws(AIJSONError) -> AIJSONValue {
        var reader = Reader(bytes: Array(data))
        reader.skipWhitespace()
        let value = try reader.value(depth: 0)
        reader.skipWhitespace()
        guard reader.atEnd else { throw .trailingContent }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        var atEnd: Bool { index >= bytes.count }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        mutating func value(depth: Int) throws(AIJSONError) -> AIJSONValue {
            guard index < bytes.count else { throw .syntax }
            switch bytes[index] {
            case UInt8(ascii: "{"): return try object(depth: depth + 1)
            case UInt8(ascii: "["): return try array(depth: depth + 1)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try literal("true"); return .bool(true)
            case UInt8(ascii: "f"): try literal("false"); return .bool(false)
            case UInt8(ascii: "n"): try literal("null"); return .null
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number()
            default: throw .syntax
            }
        }

        mutating func literal(_ text: StaticString) throws(AIJSONError) {
            let expected = Array(String(describing: text).utf8)
            guard index + expected.count <= bytes.count,
                  Array(bytes[index..<index + expected.count]) == expected else { throw .syntax }
            index += expected.count
        }

        mutating func object(depth: Int) throws(AIJSONError) -> AIJSONValue {
            guard depth <= AIJSONParser.maxDepth else { throw .tooDeep }
            index += 1
            var members: [String: AIJSONValue] = [:]
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .object(members)
            }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw .syntax }
                let key = try string()
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw .syntax }
                index += 1
                skipWhitespace()
                let member = try value(depth: depth)
                guard members.updateValue(member, forKey: key) == nil else { throw .duplicateKey }
                skipWhitespace()
                guard index < bytes.count else { throw .syntax }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(members) }
                throw .syntax
            }
        }

        mutating func array(depth: Int) throws(AIJSONError) -> AIJSONValue {
            guard depth <= AIJSONParser.maxDepth else { throw .tooDeep }
            index += 1
            var items: [AIJSONValue] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
                index += 1
                return .array(items)
            }
            while true {
                skipWhitespace()
                items.append(try value(depth: depth))
                skipWhitespace()
                guard index < bytes.count else { throw .syntax }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw .syntax
            }
        }

        mutating func hex4() throws(AIJSONError) -> UInt32 {
            guard index + 4 <= bytes.count else { throw .syntax }
            var result: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                let digit: UInt32
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a")) + 10
                case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A")) + 10
                default: throw .syntax
                }
                result = result * 16 + digit
                index += 1
            }
            return result
        }

        mutating func string() throws(AIJSONError) -> String {
            index += 1
            var out: [UInt8] = []
            while true {
                guard index < bytes.count else { throw .syntax }
                let byte = bytes[index]
                index += 1
                switch byte {
                case UInt8(ascii: "\""):
                    guard let text = String(validating: out, as: UTF8.self) else { throw .invalidUTF8 }
                    return text
                case UInt8(ascii: "\\"):
                    guard index < bytes.count else { throw .syntax }
                    let escape = bytes[index]
                    index += 1
                    switch escape {
                    case UInt8(ascii: "\""): out.append(0x22)
                    case UInt8(ascii: "\\"): out.append(0x5C)
                    case UInt8(ascii: "/"): out.append(0x2F)
                    case UInt8(ascii: "b"): out.append(0x08)
                    case UInt8(ascii: "f"): out.append(0x0C)
                    case UInt8(ascii: "n"): out.append(0x0A)
                    case UInt8(ascii: "r"): out.append(0x0D)
                    case UInt8(ascii: "t"): out.append(0x09)
                    case UInt8(ascii: "u"):
                        var scalar = try hex4()
                        if (0xD800...0xDBFF).contains(scalar) {
                            guard index + 2 <= bytes.count, bytes[index] == UInt8(ascii: "\\"),
                                  bytes[index + 1] == UInt8(ascii: "u") else { throw .syntax }
                            index += 2
                            let low = try hex4()
                            guard (0xDC00...0xDFFF).contains(low) else { throw .syntax }
                            scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                        } else if (0xDC00...0xDFFF).contains(scalar) {
                            throw .syntax
                        }
                        guard let unicode = Unicode.Scalar(scalar) else { throw .syntax }
                        out.append(contentsOf: Array(String(Character(unicode)).utf8))
                    default: throw .syntax
                    }
                case 0..<0x20:
                    throw .syntax
                default:
                    out.append(byte)
                }
            }
        }

        mutating func number() throws(AIJSONError) -> AIJSONValue {
            let start = index
            if bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard index < bytes.count else { throw .syntax }
            if bytes[index] == UInt8(ascii: "0") {
                index += 1
            } else if (UInt8(ascii: "1")...UInt8(ascii: "9")).contains(bytes[index]) {
                while index < bytes.count, isDigit(bytes[index]) { index += 1 }
            } else {
                throw .syntax
            }
            var isInteger = true
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                isInteger = false
                index += 1
                guard index < bytes.count, isDigit(bytes[index]) else { throw .syntax }
                while index < bytes.count, isDigit(bytes[index]) { index += 1 }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                isInteger = false
                index += 1
                if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                    index += 1
                }
                guard index < bytes.count, isDigit(bytes[index]) else { throw .syntax }
                while index < bytes.count, isDigit(bytes[index]) { index += 1 }
            }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            if isInteger, let exact = Int64(text) { return .integer(exact) }
            return .number(text)
        }

        func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    }
}

extension AIJSONValue {
    /// Compact UTF-8 encoding with sorted object keys.
    func encoded() -> Data {
        var out = Data()
        try! write(to: &out, limit: .max)
        return out
    }

    func encoded(maxBytes: Int) -> Data? {
        var out = Data()
        do { try write(to: &out, limit: maxBytes) }
        catch { return nil }
        return out
    }

    private enum EncodingFailure: Error { case limit }

    var encodedString: String { String(decoding: encoded(), as: UTF8.self) }

    private func write(to out: inout Data, limit: Int) throws {
        switch self {
        case .null: out.append(contentsOf: Array("null".utf8))
        case .bool(let value): out.append(contentsOf: Array((value ? "true" : "false").utf8))
        case .integer(let value): out.append(contentsOf: Array(String(value).utf8))
        case .number(let value):
            guard value.utf8.count <= limit - out.count else { throw EncodingFailure.limit }
            out.append(contentsOf: value.utf8)
        case .string(let value): try Self.writeString(value, to: &out, limit: limit)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (offset, item) in items.enumerated() {
                if offset > 0 { out.append(UInt8(ascii: ",")) }
                try item.write(to: &out, limit: limit)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let members):
            out.append(UInt8(ascii: "{"))
            for (offset, key) in members.keys.sorted().enumerated() {
                if offset > 0 { out.append(UInt8(ascii: ",")) }
                try Self.writeString(key, to: &out, limit: limit)
                out.append(UInt8(ascii: ":"))
                try members[key]?.write(to: &out, limit: limit)
            }
            out.append(UInt8(ascii: "}"))
        }
        guard out.count <= limit else { throw EncodingFailure.limit }
    }

    private static func writeString(_ text: String, to out: inout Data, limit: Int) throws {
        out.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case 0x22: out.append(contentsOf: [0x5C, 0x22])
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C])
            case 0x0A: out.append(contentsOf: [0x5C, UInt8(ascii: "n")])
            case 0x0D: out.append(contentsOf: [0x5C, UInt8(ascii: "r")])
            case 0x09: out.append(contentsOf: [0x5C, UInt8(ascii: "t")])
            case 0x08: out.append(contentsOf: [0x5C, UInt8(ascii: "b")])
            case 0x0C: out.append(contentsOf: [0x5C, UInt8(ascii: "f")])
            case 0..<0x20, 0x7F:
                out.append(contentsOf: Array(String(format: "\\u%04x", byte).utf8))
            default: out.append(byte)
            }
            guard out.count < limit else { throw EncodingFailure.limit }
        }
        out.append(UInt8(ascii: "\""))
    }
}
