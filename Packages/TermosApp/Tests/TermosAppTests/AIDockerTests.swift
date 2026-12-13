import Darwin
import Foundation
import TermosAI
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

/// Runs against the containers of Packages/TermosSSH/Tests/Fixtures/docker, started by
/// Tests/run-docker.sh, which also sets TERMOS_DOCKER_TESTS=1.
@MainActor
@Suite(
    "AI access over Docker", .serialized, .removesDefaultsSuites, .timeLimit(.minutes(5)),
    .enabled(if: ProcessInfo.processInfo.environment["TERMOS_DOCKER_TESTS"] == "1", "run Tests/run-docker.sh"))
struct AIDockerTests {
    static func variable(_ name: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
            throw AIMCPClient.Failure.malformed("missing \(name)")
        }
        return value
    }

    /// OpenSSH control sockets must fit in 104 bytes, so the state directory has a short path.
    static func stateDirectory() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".agents/temp/ai-e2e").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var template = (root + "/s-XXXXXX").utf8CString
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let directory = mkdtemp(buffer.baseAddress) else { throw POSIXError(.EIO) }
            return String(cString: directory)
        }
    }

    /// Asks for an operation and answers its card with `decision`. Returns the first answer
    /// when the operation needs no approval.
    static func call(
        _ client: AIMCPClient, _ approvals: AIApprovalCenter, _ tool: String, _ arguments: [String: Any],
        deciding decision: AIApprovalDecision
    ) async throws -> AIMCPClient.ToolResult {
        let first = try await client.call(tool, arguments)
        guard first.string("status") == "awaiting_user_approval", let approval = first.string("approval_id"),
              let id = UUID(uuidString: approval) else { return first }
        guard await eventually({ approvals.pending.contains { $0.id == id } }) else {
            throw AIMCPClient.Failure.malformed("no card for \(tool)")
        }
        approvals.decide(id, decision)
        var again = arguments
        again["approval_id"] = approval
        return try await client.call(tool, again)
    }

    /// The first line the server on `port` sends.
    nonisolated static func greeting(port: Int) throws -> String {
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
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { throw POSIXError(.EBADMSG) }
        return String(decoding: buffer[0..<count], as: UTF8.self)
    }

    @Test func agentDrivesARealServer() async throws {
        let state = try Self.stateDirectory()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let transport = OpenSSHTransport(configuration: OpenSSHConfiguration(
            stateDirectory: state + "/ssh", askpassPath: try Self.variable("TERMOS_ASKPASS_PATH"), promptTimeout: 60))
        let environment = try AppEnvironment.inMemory(
            defaults: makeDefaults(), authenticator: FakeAuthenticator(), pasteboard: FakePasteboard(),
            sleeper: GateSleeper(), transport: transport)
        await environment.start()
        let center = environment.aiAccess
        let approvals = center.approvals

        let port = try freeLoopbackPort()
        await center.configurationChanged(enabled: true, port: port)
        #expect(center.serverState == .running(port: port))
        let client = AIMCPClient(port: port, token: try center.currentToken())
        let hello = try await client.initialize()
        #expect((hello["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
        let tools = try await client.toolNames()
        #expect(Set(tools).isSuperset(of: ["list_hosts", "ssh_connect", "ssh_run", "ssh_upload", "ssh_download", "create_port_forward"]))

        let (wrongStatus, _) = try await AIMCPClient(port: port, token: "not-the-token").post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        #expect(wrongStatus == 401)
        let body = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        let common = "Authorization: Bearer \(client.token)\r\nAccept: application/json\r\nContent-Type: application/json\r\n"
        let foreignHost = try rawHTTPStatus(port: port, head: "POST /mcp HTTP/1.1\r\nHost: example.com\r\n" + common, body: body)
        #expect(foreignHost >= 400)
        let foreignOrigin = try rawHTTPStatus(
            port: port, head: "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://example.com\r\n" + common, body: body)
        #expect(foreignOrigin == 403)

        let identity = try await addPasswordIdentity(environment, name: "fixture", username: "tester", password: "fixture-pass")
        let fixturePort = try #require(Int(try Self.variable("TERMOS_DOCKER_PORT_PASSWORD")))
        let created = try await environment.hosts.create(NewHost(
            label: "fixture", hostname: "127.0.0.1", port: fixturePort, folderID: nil, identityID: identity.id, jumpHostID: nil))
        var edit = HostEdit(created)
        edit.aiVisible = true
        edit.aiConfirmation = .alwaysConfirm
        let host = try await environment.hosts.update(created.id, edit)
        await environment.library.reload()

        let listed = try await client.call("list_hosts")
        #expect(listed.text.contains(host.id.uuidString))

        let connecting = Task { try await client.call("ssh_connect", ["host_id": host.id.uuidString]) }
        #expect(await eventually { !center.sessions.waitingSessions.isEmpty })
        center.sessions.waitingSessions.first?.command.answer(.trust)
        let connected = try await connecting.value
        let session = try #require(connected.string("session_id"))
        #expect(connected.json["connected"] as? Bool == true)

        let allowed = try await Self.call(client, approvals, "ssh_run", ["session_id": session, "command": "echo agent-$((40+2))"], deciding: .allowOnce)
        #expect(allowed.string("output")?.contains("agent-42") == true, "\(allowed.text)")
        let output = allowed.string("output") ?? ""
        #expect(!output.contains("fixture-pass"))

        let denied = try await Self.call(client, approvals, "ssh_run", ["session_id": session, "command": "touch denied.txt"], deciding: .reject)
        #expect(denied.isError && denied.text.contains("rejected"))
        let check = try await Self.call(client, approvals, "ssh_run", ["session_id": session, "command": "test -e denied.txt; echo exists=$?"], deciding: .allowOnce)
        #expect(check.string("output")?.contains("exists=1") == true, "\(check.text)")

        let uploaded = try await Self.call(client, approvals, "ssh_upload", [
            "session_id": session, "remote_path": "/home/tester/agent.txt", "content": "payload from agent\n",
        ], deciding: .allowOnce)
        #expect(!uploaded.isError, "\(uploaded.text)")
        let downloaded = try await Self.call(client, approvals, "ssh_download", [
            "session_id": session, "remote_path": "/home/tester/agent.txt",
        ], deciding: .allowOnce)
        #expect(downloaded.string("content") == "payload from agent\n", "\(downloaded.text)")

        let stopped = "/home/tester/stopped-\(UUID().uuidString.prefix(8))"
        let long = Task { try await Self.call(client, approvals, "ssh_run", ["session_id": session, "command": "sleep 3; touch \(stopped)"], deciding: .allowOnce) }
        let watchID = try #require(UUID(uuidString: session))
        #expect(await eventually { center.sessions.session(watchID)?.isRunning == true })
        try await Task.sleep(for: .milliseconds(500))
        center.sessions.takeOver(watchID)
        #expect(try await long.value.isError)
        #expect(center.sessions.session(watchID)?.transcript.last?.outcome == .failed(.cancelled))
        center.sessions.handBack(watchID)
        try await Task.sleep(for: .seconds(4))
        let leftover = try await Self.call(client, approvals, "ssh_run", [
            "session_id": session, "command": "test -e \(stopped); echo exists=$?; ps -o args | grep -c '[s]leep 3'",
        ], deciding: .allowOnce)
        #expect(leftover.string("output")?.contains("exists=1\n0") == true, "\(leftover.text)")

        let listen = try freeLoopbackPort()
        let forward = try await client.call("create_port_forward", [
            "host_id": host.id.uuidString, "direction": "local_to_remote",
            "rules": [["listen_port": listen, "dest_host": "127.0.0.1", "dest_port": 22]],
        ])
        let forwardID = try #require(forward.string("id"))
        let enabling = Task { try await client.call("set_port_forward_enabled", ["forward_id": forwardID, "enabled": true]) }
        #expect(await eventually { approvals.pending.count == 1 })
        let card = try #require(approvals.pending.first)
        #expect(!card.offersSessionDecision)
        approvals.decide(card.id, .allowOnce)
        let enabled = try await enabling.value
        #expect(enabled.string("status") == "active", "\(enabled.text)")
        let greeting = try await Task.detached { try Self.greeting(port: listen) }.value
        #expect(greeting.hasPrefix("SSH-2.0-"))
        let disabled = try await client.call("set_port_forward_enabled", ["forward_id": forwardID, "enabled": false])
        #expect(disabled.json["enabled"] as? Bool == false)
        #expect(try await client.call("delete_port_forward", ["forward_id": forwardID]).isError == false)

        #expect(await eventually { center.activity.entries.contains { $0.action == .command && $0.result == .rejected } })
        let entries = center.activity.entries
        #expect(entries.contains { $0.action == .upload && $0.result == .succeeded })
        #expect(!entries.contains { $0.detail.contains("fixture-pass") })

        var hide = HostEdit(host)
        hide.aiVisible = false
        _ = try await environment.hosts.update(host.id, hide)
        await environment.library.reload()
        #expect(await eventually { center.sessions.sessions.isEmpty })
        let refused = try await client.call("ssh_connect", ["host_id": host.id.uuidString])
        #expect(refused.isError)
        #expect(try await client.call("list_hosts").text.contains(host.id.uuidString) == false)

        await center.shutdown()
        await environment.sessions.shutdown(deadline: .seconds(10))
    }
}
