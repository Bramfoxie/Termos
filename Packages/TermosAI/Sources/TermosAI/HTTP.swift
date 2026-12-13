import CryptoKit
import Foundation

enum AIRequestPolicy: Sendable {
    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard origin.utf8.allSatisfy({ (33...126).contains($0) }),
              !origin.contains(","), !origin.contains("%"),
              let parts = URLComponents(string: origin),
              parts.user == nil, parts.password == nil, parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil,
              let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let suffix = origin.range(of: "://") else { return false }
        let authority = origin[suffix.upperBound...].lowercased()
        return ["localhost", "127.0.0.1", "[::1]"].contains { host in
            if authority == host { return true }
            guard authority.hasPrefix(host + ":") else { return false }
            let port = authority.dropFirst(host.count + 1)
            return !port.isEmpty && port.utf8.allSatisfy { (48...57).contains($0) }
                && UInt16(port) != nil
        }
    }

    static func allowsHost(_ header: String?, port: UInt16) -> Bool {
        guard let header = header?.lowercased() else { return false }
        return ["127.0.0.1", "localhost"].contains { host in
            header == "\(host):\(port)" || (port == 80 && header == host)
        }
    }

    static func acceptsJSON(_ header: String?) -> Bool {
        guard let header, let ranges = split(header, on: ",") else { return false }
        let ranks = ["*/*": 0, "application/*": 1, "application/json": 2]
        var best = (rank: -1, quality: 0)
        for range in ranges where !range.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let (media, quality, parameterized) = mediaRange(range) else { return false }
            guard !parameterized, let rank = ranks[media], rank >= best.rank else { continue }
            best = (rank, rank == best.rank ? min(best.quality, quality) : quality)
        }
        return best.quality > 0
    }

    private static func mediaRange(_ range: Substring) -> (String, Int, Bool)? {
        guard let fields = split(String(range), on: ";"), let first = fields.first else { return nil }
        let media = first.trimmingCharacters(in: .whitespaces).lowercased()
        let types = media.split(separator: "/", omittingEmptySubsequences: false)
        guard types.count == 2, types.allSatisfy(isToken),
              types[0] != "*" || types[1] == "*" else { return nil }
        var quality = 1000
        var parameters = Set<String>()
        for field in fields.dropFirst() {
            let pair = field.trimmingCharacters(in: .whitespaces).split(
                separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, isToken(pair[0]), isParameterValue(pair[1]),
                  !parameters.contains("q"), parameters.insert(pair[0].lowercased()).inserted else { return nil }
            if pair[0].lowercased() == "q" {
                guard let parsed = parseQuality(pair[1]) else { return nil }
                quality = parsed
            }
        }
        return (media, quality, parameters.contains { $0 != "q" })
    }

    private static func parseQuality(_ text: Substring) -> Int? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2, whole == "0" || whole == "1" else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 3, fraction.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let value = Int(fraction + String(repeating: "0", count: 3 - fraction.count)) ?? 0
        if whole == "1" { return value == 0 ? 1000 : nil }
        return value
    }

    private static func isToken(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy(AIHTTPParser.isTokenByte)
    }

    private static func isParameterValue(_ value: Substring) -> Bool {
        if isToken(value) { return true }
        guard value.count >= 2, value.first == "\"", value.last == "\"" else { return false }
        var escaped = false
        for byte in value.dropFirst().dropLast().utf8 {
            guard byte == 9 || (32...126).contains(byte) else { return false }
            if escaped { escaped = false; continue }
            if byte == 34 { return false }
            escaped = byte == 92
        }
        return !escaped
    }

    private static func split(_ text: String, on delimiter: Character) -> [Substring]? {
        var fields: [Substring] = []
        var start = text.startIndex
        var quoted = false
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            if quoted && character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle(); continue }
            if !quoted && character == delimiter {
                fields.append(text[start..<index])
                start = text.index(after: index)
            }
        }
        guard !quoted, !escaped else { return nil }
        fields.append(text[start...])
        return fields
    }

    static func constantTimeEquals(_ presented: String, _ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        return constantTimeEquals(tokenDigest(presented), tokenDigest(token))
    }

    static func tokenDigest(_ value: String) -> SHA256.Digest { SHA256.hash(data: Data(value.utf8)) }

    static func constantTimeEquals(_ left: SHA256.Digest, _ right: SHA256.Digest) -> Bool {
        var diff: UInt8 = 0
        for (lhs, rhs) in zip(left, right) { diff |= lhs ^ rhs }
        return diff == 0
    }

    static func bearer(_ header: String?) -> String {
        guard let header, header.prefix(7).lowercased() == "bearer " else { return "" }
        return String(header.dropFirst(7).drop(while: { $0 == " " }))
    }
}

struct AIHTTPHead: Sendable {
    var method: String
    var target: String
    var version: String
    var headers: [String: String]

    var path: String {
        String(target.split(separator: "?", maxSplits: 1).first ?? Substring(target))
    }

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

enum AIHTTPParseOutcome: Sendable {
    case needMore
    case head(head: AIHTTPHead, headerBytes: Int)
    case failure(status: Int, message: String)
}

enum AIHTTPParser: Sendable {
    static let maxHeaderBytes = 32 * 1024
    static let maxBodyBytes = 1 * 1024 * 1024

    static func parseHead(from buffer: Data) -> AIHTTPParseOutcome {
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count >= maxHeaderBytes + 4 {
                return .failure(status: 431, message: "Headers too large")
            }
            return .needMore
        }
        let headerBytes = buffer.distance(from: buffer.startIndex, to: range.lowerBound)
        if headerBytes > maxHeaderBytes {
            return .failure(status: 431, message: "Headers too large")
        }
        guard let text = String(data: buffer.prefix(headerBytes), encoding: .utf8) else {
            return .failure(status: 400, message: "Malformed request")
        }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return .failure(status: 400, message: "Malformed request") }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty,
              requestLine[0].utf8.allSatisfy(isTokenByte),
              isOriginForm(requestLine[1]) else {
            return .failure(status: 400, message: "Malformed request line")
        }
        let version = String(requestLine[2])
        guard version == "HTTP/1.1" else {
            return .failure(status: 400, message: "Unsupported HTTP version")
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(status: 400, message: "Malformed header")
            }
            let field = line[..<colon]
            let rawValue = line[line.index(after: colon)...]
            guard !field.isEmpty, field.utf8.allSatisfy(isTokenByte),
                  rawValue.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else {
                return .failure(status: 400, message: "Malformed header")
            }
            let name = field.lowercased()
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if let previous = headers[name] {
                guard name == "accept" || name == "connection" else {
                    return .failure(status: 400, message: "Duplicate header")
                }
                headers[name] = previous + "," + value
            } else {
                headers[name] = value
            }
        }
        return .head(
            head: AIHTTPHead(
                method: String(requestLine[0]),
                target: String(requestLine[1]),
                version: version,
                headers: headers),
            headerBytes: headerBytes + 4)
    }

    private static func isOriginForm(_ target: Substring) -> Bool {
        guard target.hasPrefix("/"), !target.hasPrefix("//") else { return false }
        var bytes = target.utf8.makeIterator()
        while let byte = bytes.next() {
            switch byte {
            case 37:
                for _ in 0..<2 {
                    guard let hex = bytes.next(), (48...57).contains(hex)
                            || (65...70).contains(hex) || (97...102).contains(hex) else { return false }
                }
            case 63:
                continue
            case 47, 48...57, 65...90, 97...122:
                continue
            default:
                guard "-._~!$&'()*+,;=:@".utf8.contains(byte) else { return false }
            }
        }
        return true
    }

    fileprivate static func isTokenByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || "!#$%&'*+-.^`_|~".utf8.contains(byte)
    }

    enum BodyPlan: Sendable {
        case length(Int)
        case reject(status: Int, message: String)
    }

    static func bodyPlan(for head: AIHTTPHead) -> BodyPlan {
        if head.header("transfer-encoding") != nil {
            return .reject(status: 400, message: "Transfer-Encoding is not supported")
        }
        guard let raw = head.header("content-length") else {
            return .reject(status: 411, message: "Content-Length is required")
        }
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }) else {
            return .reject(status: 400, message: "Invalid Content-Length")
        }
        guard let length = Int(raw), length <= maxBodyBytes else {
            return .reject(status: 413, message: "Request too large")
        }
        return .length(length)
    }

    static func keepAlive(head: AIHTTPHead, responseConnection: String?) -> Bool {
        let tokens = head.header("connection")?.lowercased().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        return head.version == "HTTP/1.1" && !tokens.contains("close")
    }

    static func response(
        status: Int, reason: String, headers: [(String, String)], body: Data?, version: String, keepAlive: Bool
    ) -> Data {
        var text = "\(version) \(status) \(reason)\r\n"
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        text += "Content-Length: \(body?.count ?? 0)\r\n\r\n"
        var data = Data(text.utf8)
        if let body { data.append(body) }
        return data
    }
}
