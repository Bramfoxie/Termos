import Foundation

enum AIRequestPolicy: Sendable {
    static func isLoopbackOrigin(_ origin: String) -> Bool {
        guard let parts = URLComponents(string: origin),
              let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              var host = parts.host?.lowercased() else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    static func acceptsJSON(_ header: String?) -> Bool {
        guard let header else { return true }
        let tokens = header.split(separator: ",").map { part in
            part.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
        }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return tokens.contains("application/json")
            || tokens.contains("*/json")
            || tokens.contains("*/*")
            || tokens.contains("application/*")
    }

    static func constantTimeEquals(_ presented: String, _ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let left = Array(presented.utf8), right = Array(token.utf8)
        guard left.count == right.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<left.count { diff |= left[i] ^ right[i] }
        return diff == 0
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
            if buffer.count > maxHeaderBytes + 4 {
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
        let requestLine = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard requestLine.count == 3 else {
            return .failure(status: 400, message: "Malformed request line")
        }
        let version = String(requestLine[2])
        guard version == "HTTP/1.0" || version == "HTTP/1.1" else {
            return .failure(status: 400, message: "Unsupported HTTP version")
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(status: 400, message: "Malformed header")
            }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.utf8.allSatisfy({ $0 < 128 && $0 > 32 && $0 != 58 }) else {
                return .failure(status: 400, message: "Malformed header")
            }
            if headers[name] == nil {
                headers[name] = value
            } else {
                headers[name] = headers[name]! + "," + value
            }
        }
        return .head(
            head: AIHTTPHead(
                method: String(requestLine[0]).uppercased(),
                target: String(requestLine[1]),
                version: version,
                headers: headers),
            headerBytes: headerBytes + 4)
    }

    enum BodyPlan: Sendable {
        case length(Int)
        case reject(status: Int, message: String)
    }

    static func bodyPlan(for head: AIHTTPHead) -> BodyPlan {
        if let transfer = head.header("transfer-encoding")?.lowercased(),
           transfer.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains("chunked") {
            return .reject(status: 400, message: "Chunked request bodies are not supported")
        }
        guard let raw = head.header("content-length") else {
            return .reject(status: 411, message: "Content-Length is required")
        }
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 1, let length = Int(parts[0]), length >= 0 else {
            return .reject(status: 400, message: "Invalid Content-Length")
        }
        if length > maxBodyBytes {
            return .reject(status: 413, message: "Request too large")
        }
        return .length(length)
    }

    static func keepAlive(head: AIHTTPHead, responseConnection: String?) -> Bool {
        let requestToken = head.header("connection")?.lowercased() ?? ""
        if head.version == "HTTP/1.0" { return requestToken.contains("keep-alive") }
        return !requestToken.contains("close")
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
