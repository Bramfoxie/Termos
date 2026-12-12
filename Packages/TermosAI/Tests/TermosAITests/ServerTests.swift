import Darwin
import Foundation
import Testing

@testable import TermosAI

final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: String
    var value: String {
        get { lock.withLock { token } }
        set { lock.withLock { token = newValue } }
    }
    init(_ value: String) { token = value }
}

struct RunningServer: Sendable {
    var server: TermosAIServer
    var fixtures: TestFixtures
    var token: TokenBox
    var port: UInt16
}

func startServer(
    executorConfiguration: AIToolExecutor.Configuration = AIToolExecutor.Configuration(),
    readTimeout: TimeInterval = 30,
    idleTimeout: TimeInterval = 120
) async throws -> RunningServer {
    let fixtures = TestFixtures.make(executorConfiguration: executorConfiguration)
    _ = await seedHost(fixtures, label: "web", policy: .autoRun)
    let token = TokenBox("test-token")
    let server = TermosAIServer(
        configuration: TermosAIServerConfiguration(
            port: 0, readTimeout: readTimeout, idleTimeout: idleTimeout,
            tokenProvider: { token.value }),
        dependencies: AIToolDependencies(
            hosts: fixtures.store, groups: fixtures.store, forwards: fixtures.store,
            sessions: fixtures.sessions, transfers: fixtures.sessions,
            approvals: fixtures.gate, redactor: AIPassThroughRedactor()))
    server.start()
    var port: UInt16?
    for _ in 0..<500 {
        if let actual = server.actualPort { port = actual; break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let bound = try #require(port)
    return RunningServer(server: server, fixtures: fixtures, token: token, port: bound)
}

func post(
    port: UInt16, path: String = "/mcp", body: Data? = nil, method: String = "POST",
    headers: [String: String] = [:]
) async throws -> (Int, Data) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
    request.httpMethod = method
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    request.httpBody = body
    request.timeoutInterval = 10
    let (data, response) = try await URLSession.shared.data(for: request)
    return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
}

func rpcBody(_ method: String, id: Any? = 1, params: [String: Any] = [:]) throws -> Data {
    var object: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
    if let id { object["id"] = id } else { object.removeValue(forKey: "id") }
    return try JSONSerialization.data(withJSONObject: object)
}

func authHeaders(_ token: String) -> [String: String] {
    [
        "Authorization": "Bearer \(token)",
        "Accept": "application/json",
        "Content-Type": "application/json",
        "MCP-Protocol-Version": "2025-06-18",
    ]
}

@Test func roundTripOverURLSession() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    let (status, data) = try await post(
        port: running.port, body: try rpcBody("initialize", params: ["protocolVersion": "2025-03-26"]),
        headers: authHeaders(running.token.value))
    #expect(status == 200)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let result = try #require(object["result"] as? [String: Any])
    #expect(result["protocolVersion"] as? String == "2025-03-26")

    let (listStatus, listData) = try await post(
        port: running.port, body: try rpcBody("tools/list"), headers: authHeaders(running.token.value))
    #expect(listStatus == 200)
    let listObject = try #require(try JSONSerialization.jsonObject(with: listData) as? [String: Any])
    let listResult = try #require(listObject["result"] as? [String: Any])
    #expect((listResult["tools"] as? [[String: Any]])?.count == 19)

    let (callStatus, callData) = try await post(
        port: running.port,
        body: try rpcBody("tools/call", params: ["name": "list_hosts", "arguments": [:]]),
        headers: authHeaders(running.token.value))
    #expect(callStatus == 200)
    let callObject = try #require(try JSONSerialization.jsonObject(with: callData) as? [String: Any])
    let callResult = try #require(callObject["result"] as? [String: Any])
    #expect(callResult["isError"] as? Bool == false)

    let (noteStatus, noteData) = try await post(
        port: running.port, body: try rpcBody("ping", id: nil),
        headers: authHeaders(running.token.value))
    #expect(noteStatus == 202)
    #expect(noteData.isEmpty)
}

@Test func authenticationIsRequired() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    let body = try rpcBody("ping")
    let (missing, _) = try await post(port: running.port, body: body, headers: [
        "Accept": "application/json", "Content-Type": "application/json"])
    #expect(missing == 401)
    let (wrong, _) = try await post(
        port: running.port, body: body, headers: authHeaders("wrong-token"))
    #expect(wrong == 401)
}

@Test func emptyConfiguredTokenNeverAuthenticates() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    running.token.value = ""
    let (status, _) = try await post(
        port: running.port, body: try rpcBody("ping"), headers: [
            "Accept": "application/json", "Content-Type": "application/json"])
    #expect(status == 401)
}

@Test func tokenRegenerationTakesEffectWithoutRestart() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    running.token.value = "rotated-token"
    let body = try rpcBody("ping")
    let (old, _) = try await post(port: running.port, body: body, headers: authHeaders("test-token"))
    #expect(old == 401)
    let (fresh, _) = try await post(
        port: running.port, body: body, headers: authHeaders("rotated-token"))
    #expect(fresh == 200)
}

@Test func requestPolicyIsEnforced() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    let body = try rpcBody("ping")
    let (foreignOrigin, _) = try await post(port: running.port, body: body, headers:
        authHeaders(running.token.value).merging(["Origin": "http://evil.com"]) { _, new in new })
    #expect(foreignOrigin == 403)
    let (loopbackOrigin, _) = try await post(port: running.port, body: body, headers:
        authHeaders(running.token.value).merging(["Origin": "http://localhost:3000"]) { _, new in new })
    #expect(loopbackOrigin == 200)
    let (badAccept, _) = try await post(port: running.port, body: body, headers:
        authHeaders(running.token.value).merging(["Accept": "text/html"]) { _, new in new })
    #expect(badAccept == 406)
    let (badVersion, _) = try await post(port: running.port, body: body, headers:
        authHeaders(running.token.value).merging(["MCP-Protocol-Version": "2000-01-01"]) { _, new in new })
    #expect(badVersion == 400)
    let (wrongMethod, _) = try await post(
        port: running.port, path: "/mcp", method: "GET", headers: authHeaders(running.token.value))
    #expect(wrongMethod == 405)
    let (wrongPath, _) = try await post(
        port: running.port, path: "/nope", body: body, headers: authHeaders(running.token.value))
    #expect(wrongPath == 404)
}

final class RawSocket {
    let fd: Int32
    let port: UInt16
    private var buffer = Data()

    init(port: UInt16) throws {
        self.port = port
        let candidate = socket(AF_INET, SOCK_STREAM, 0)
        guard candidate >= 0 else { throw NSError(domain: "test", code: 10) }
        fd = candidate
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = 0x0100007F
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(candidate, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(candidate)
            throw NSError(domain: "test", code: 11)
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
    }

    func writeText(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    func readResponse() -> (status: Int, body: Data)? {
        func fill(until predicate: (Data) -> Bool) -> Bool {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while !predicate(buffer) {
                let count = chunk.withUnsafeMutableBytes {
                    recv(fd, $0.baseAddress, $0.count, 0)
                }
                if count <= 0 { return false }
                buffer.append(contentsOf: chunk.prefix(count))
                if buffer.count > 4 * 1024 * 1024 { return false }
            }
            return true
        }
        guard fill(until: { $0.range(of: Data("\r\n\r\n".utf8)) != nil }) else { return nil }
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: buffer.prefix(upTo: range.lowerBound), encoding: .utf8) else {
            return nil
        }
        let statusLine = head.components(separatedBy: "\r\n").first ?? ""
        let status = Int(statusLine.split(separator: " ").dropFirst().first.map(String.init) ?? "") ?? -1
        var length = 0
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces).lowercased()
            }
            if parts.count == 2, parts[0] == "content-length" { length = Int(parts[1]) ?? 0 }
        }
        let total = range.upperBound + length
        guard fill(until: { $0.count >= total }) else { return nil }
        let body = Data(buffer[range.upperBound..<total])
        buffer = Data(buffer.dropFirst(total))
        return (status, body)
    }

    func didReachEOF() -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) == 0
    }

    func closeSocket() { close(fd) }
}

func rawRequest(
    _ socket: RawSocket, body: String, extraHeaders: [String] = []
) -> (status: Int, body: Data)? {
    var text = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(socket.port)\r\nAccept: application/json\r\n"
    text += "Content-Length: \(body.utf8.count)\r\n"
    for header in extraHeaders { text += "\(header)\r\n" }
    text += "\r\n\(body)"
    socket.writeText(text)
    return socket.readResponse()
}

@Test func rawTransportRejectsBadFraming() throws {
    let box = TokenBox("unused")
    let server = TermosAIServer(
        configuration: TermosAIServerConfiguration(
            port: 0, readTimeout: 5, idleTimeout: 5, tokenProvider: { box.value }),
        dependencies: AIToolDependencies(
            hosts: FakeStore(), groups: FakeStore(), forwards: FakeStore(),
            sessions: FakeSessions(), transfers: FakeSessions(),
            approvals: FakeGate(), redactor: AIPassThroughRedactor()))
    server.start()
    defer { server.stop() }
    var port: UInt16?
    for _ in 0..<500 {
        if let actual = server.actualPort { port = actual; break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    let bound = try #require(port)

    let chunked = try RawSocket(port: bound)
    defer { chunked.closeSocket() }
    let prefix = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(bound)\r\nAccept: application/json\r\n"
    chunked.writeText(prefix + "Transfer-Encoding: chunked\r\n\r\n")
    #expect(chunked.readResponse()?.status == 400)

    let noLength = try RawSocket(port: bound)
    defer { noLength.closeSocket() }
    noLength.writeText(prefix + "\r\n")
    #expect(noLength.readResponse()?.status == 411)

    let huge = try RawSocket(port: bound)
    defer { huge.closeSocket() }
    huge.writeText(prefix + "Content-Length: 2097152\r\n\r\n")
    #expect(huge.readResponse()?.status == 413)

    var big = "POST /mcp HTTP/1.1\r\n"
    for i in 0..<900 { big += "X-Pad-\(i): abcdefghijklmnopqrstuvwxyz0123456789\r\n" }
    big += "\r\n"
    let bigHeaders = try RawSocket(port: bound)
    defer { bigHeaders.closeSocket() }
    bigHeaders.writeText(big)
    #expect(bigHeaders.readResponse()?.status == 431)

    let garbage = try RawSocket(port: bound)
    defer { garbage.closeSocket() }
    garbage.writeText("GARBAGE\r\n\r\n")
    #expect(garbage.readResponse()?.status == 400)
}

@Test func repeatedAuthFailuresCloseTheConnection() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    for _ in 0..<8 {
        let socket = try RawSocket(port: running.port)
        defer { socket.closeSocket() }
        let response = rawRequest(socket, body: "",
                                 extraHeaders: ["Authorization: Bearer wrong"])
        #expect(response?.status == 401)
        #expect(socket.didReachEOF())
    }
}

@Test func rawPipelinePreservesResponsesAcrossTokenRotation() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    let socket = try RawSocket(port: running.port)
    defer { socket.closeSocket() }
    let body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}"
    func request(_ token: String) -> String {
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(running.port)\r\nAccept: application/json\r\n"
            + "Authorization: bearer \(token)\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
    }
    socket.writeText(request(running.token.value) + request(running.token.value))
    #expect(socket.readResponse()?.status == 200)
    #expect(socket.readResponse()?.status == 200)
    running.token.value = "rotated"
    socket.writeText(request("rotated"))
    #expect(socket.readResponse()?.status == 200)
}

@Test func connectionCapIsEnforced() async throws {
    let running = try await startServer()
    defer { running.server.stop() }
    var held: [RawSocket] = []
    defer { held.forEach { $0.closeSocket() } }
    for _ in 0..<8 { held.append(try RawSocket(port: running.port)) }
    for _ in 0..<500 {
        if running.server.activeConnectionCount == 8 { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(running.server.activeConnectionCount == 8)
    await #expect(throws: Error.self) {
        _ = try await post(port: running.port, body: try rpcBody("ping"),
                           headers: authHeaders(running.token.value))
    }
    held.removeFirst().closeSocket()
    for _ in 0..<500 {
        if running.server.activeConnectionCount < 8 { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let (status, _) = try await post(port: running.port, body: rpcBody("ping"),
                                     headers: authHeaders(running.token.value))
    #expect(status == 200)
}
