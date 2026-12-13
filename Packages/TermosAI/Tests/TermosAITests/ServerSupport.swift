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

struct ServerOptions {
    var port: UInt16 = 0
    var maxConnections = 8
    var maxInFlight = 8
    var readTimeout: TimeInterval = 30
    var idleTimeout: TimeInterval = 120
    var writeTimeout: TimeInterval = 30
    var maxRequestDuration: TimeInterval = 240
    var executor = AIToolExecutor.Configuration()
}

struct RunningServer: Sendable {
    var server: TermosAIServer
    var harness: Harness
    var token: TokenBox
    var port: UInt16

    var clock: ManualClock { harness.clock }
}

func makeServer(
    _ options: ServerOptions = ServerOptions(), harness: Harness = Harness.make(),
    token: TokenBox = TokenBox("test-token")
) -> (server: TermosAIServer, harness: Harness, token: TokenBox) {
    let server = TermosAIServer(
        configuration: TermosAIServerConfiguration(
            port: options.port, maxConnections: options.maxConnections, maxInFlight: options.maxInFlight,
            readTimeout: options.readTimeout, idleTimeout: options.idleTimeout,
            writeTimeout: options.writeTimeout, maxRequestDuration: options.maxRequestDuration,
            tokenProvider: { token.value }, executorConfiguration: options.executor, clock: harness.clock),
        dependencies: harness.dependencies)
    return (server, harness, token)
}

/// Runs the body against a started server and always stops it afterwards.
func withServer(
    _ options: ServerOptions = ServerOptions(),
    _ body: (RunningServer) async throws -> Void
) async throws {
    let made = makeServer(options)
    let port = try await made.server.start()
    let running = RunningServer(server: made.server, harness: made.harness, token: made.token, port: port)
    do {
        try await body(running)
    } catch {
        await made.server.stop()
        throw error
    }
    await made.server.stop()
}

/// Polls until the condition holds. It synchronizes with state the server changes on its own
/// queue; it never stands in for the passage of the clock under test.
func eventually(
    _ description: String = "", sourceLocation: SourceLocation = #_sourceLocation,
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async -> Bool
) async {
    let deadline = ContinuousClock.now + .seconds(5)
    repeat {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    } while ContinuousClock.now < deadline
    Issue.record("Condition never held: \(description)", sourceLocation: sourceLocation)
}

let pingBody = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}"

/// A well-formed request. `omit` removes a header by lowercase name; `extra` adds raw lines.
func requestText(
    port: UInt16, body: String = pingBody, token: String = "test-token",
    extra: [String] = [], omit: Set<String> = [], contentLength: Int? = nil,
    method: String = "POST", target: String = "/mcp"
) -> String {
    var lines = ["\(method) \(target) HTTP/1.1"]
    if !omit.contains("host") { lines.append("Host: 127.0.0.1:\(port)") }
    if !omit.contains("accept") { lines.append("Accept: application/json") }
    if !omit.contains("authorization") { lines.append("Authorization: Bearer \(token)") }
    if !omit.contains("content-length") { lines.append("Content-Length: \(contentLength ?? body.utf8.count)") }
    lines += extra
    return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
}

extension RunningServer {
    func client() throws -> RawClient { try RawClient(port: port) }

    /// Sends one request and returns the response. A 401 is held back by the authentication delay,
    /// so the clock is moved past it once the delay is pending.
    func exchange(
        _ text: String, expecting: Int? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> RawClient.Read {
        let socket = try client()
        socket.send(text)
        if expecting == 401 {
            await eventually("authentication delay pending", sourceLocation: sourceLocation) {
                clock.remaining.contains { $0 < .seconds(1) }
            }
            clock.advance(by: .milliseconds(200))
        }
        return await socket.readResponse()
    }
}

func toolPayload(_ response: RawClient.Response) throws -> [String: Any] {
    let reply = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    let result = try #require(reply["result"] as? [String: Any])
    let content = try #require(result["content"] as? [[String: Any]])
    let text = try #require(content.first?["text"] as? String)
    return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

func runBody(session: UUID, command: String, approval: UUID? = nil) -> String {
    var arguments = "\"session_id\":\"\(session.uuidString)\",\"command\":\"\(command)\""
    if let approval { arguments += ",\"approval_id\":\"\(approval.uuidString)\"" }
    return "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":"
        + "{\"name\":\"ssh_run\",\"arguments\":{\(arguments)}}}"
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
