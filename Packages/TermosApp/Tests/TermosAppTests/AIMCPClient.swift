import Darwin
import Foundation
import Testing

/// Speaks the MCP JSON profile of the Termos server over HTTP, as a client would.
@MainActor
struct AIMCPClient {
    struct ToolResult {
        var text: String
        var isError: Bool

        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        }

        func string(_ key: String) -> String? { json[key] as? String }
    }

    enum Failure: Error {
        case status(Int, String)
        case malformed(String)
    }

    var port: Int
    var token: String

    var headers: [String: String] {
        [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "Content-Type": "application/json",
            "MCP-Protocol-Version": "2025-06-18",
        ]
    }

    func post(_ body: [String: Any], headers extra: [String: String]? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        for (key, value) in extra ?? headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 60
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
    }

    func rpc(_ method: String, params: [String: Any] = [:], id: Int = 1) async throws -> [String: Any] {
        let (status, data) = try await post(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        guard status == 200 else { throw Failure.status(status, String(decoding: data, as: UTF8.self)) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.malformed(String(decoding: data, as: UTF8.self))
        }
        return object
    }

    func initialize() async throws -> [String: Any] {
        try await rpc("initialize", params: [
            "protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "termos-tests", "version": "1"],
        ])
    }

    func toolNames() async throws -> [String] {
        let response = try await rpc("tools/list")
        let tools = (response["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        return tools.compactMap { $0["name"] as? String }
    }

    func call(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> ToolResult {
        let response = try await rpc("tools/call", params: ["name": tool, "arguments": arguments])
        guard let result = response["result"] as? [String: Any] else {
            throw Failure.malformed(String(describing: response))
        }
        let content = result["content"] as? [[String: Any]] ?? []
        let text = content.compactMap { $0["text"] as? String }.joined()
        return ToolResult(text: text, isError: result["isError"] as? Bool ?? false)
    }
}

/// Sends one raw HTTP request, so a test can set Host and Origin as a browser or a remote
/// page would. Returns the status code of the response.
func rawHTTPStatus(port: Int, head: String, body: String) throws -> Int {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { close(descriptor) }
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port)).bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
    let request = head + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
    _ = request.withCString { send(descriptor, $0, strlen($0), 0) }
    var buffer = [UInt8](repeating: 0, count: 4096)
    var received = Data()
    while !received.contains(0x0A) {
        let count = recv(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { break }
        received.append(contentsOf: buffer[0..<count])
    }
    let line = String(decoding: received, as: UTF8.self).split(separator: "\r\n").first ?? ""
    let parts = line.split(separator: " ")
    guard parts.count >= 2, let status = Int(parts[1]) else { throw POSIXError(.EBADMSG) }
    return status
}
