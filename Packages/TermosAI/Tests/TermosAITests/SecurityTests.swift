import Foundation
import Testing

@testable import TermosAI

@Test func hiddenHostsAreUnreachableByID() async throws {
    let fixtures = TestFixtures.make()
    let hidden = await seedHost(fixtures, label: "secret", exposed: false)
    let args: [String: Any] = ["host_id": hidden.id.uuidString]
    #expect((try await call(fixtures.executor, "get_host", args)).text == "host not found")
    #expect(try await call(fixtures.executor, "update_host", args.merging(["label": "x"]) { _, new in new }).isError)
    #expect(try await call(fixtures.executor, "delete_host", args).isError)
    #expect(try await call(fixtures.executor, "move_host", args).isError)
    #expect(try await call(fixtures.executor, "ssh_connect", args).isError)
    #expect((try await call(fixtures.executor, "ssh_connect", args)).text == "host not found")
}

@Test func forwardsOfHiddenHostsAreHidden() async throws {
    let fixtures = TestFixtures.make()
    let hidden = await seedHost(fixtures, exposed: false)
    let visible = await seedHost(fixtures, label: "visible")
    let store = fixtures.store
    await store.insertForward(AIForward(
        name: "hidden-tunnel", direction: .localToRemote, hostID: hidden.id,
        rules: [AIForwardRule(listenPort: 8080, destHost: "x", destPort: 80)]))
    let created = try await call(fixtures.executor, "create_port_forward", [
        "direction": "local_to_remote", "host_id": visible.id.uuidString,
        "rules": [["listen_port": 9090, "dest_port": 90]],
    ])
    #expect(!created.isError)
    let listed = try array(try await call(fixtures.executor, "list_port_forwards"))
    #expect(listed.count == 1)
    #expect(listed.first?["name"] as? String == "")
    let hiddenForward = try #require(await store.listForwards().first { $0.name == "hidden-tunnel" })
    #expect(try await call(fixtures.executor, "delete_port_forward", [
        "forward_id": hiddenForward.id.uuidString]).isError)
    #expect(try await call(fixtures.executor, "set_port_forward_enabled", [
        "forward_id": hiddenForward.id.uuidString, "enabled": true]).isError)
    #expect(try await call(fixtures.executor, "create_port_forward", [
        "direction": "local_to_remote", "host_id": hidden.id.uuidString,
        "rules": [["listen_port": 1, "dest_port": 1]],
    ]).isError)
}

@Test func groupsWithoutVisibleHostsAreOmitted() async throws {
    let fixtures = TestFixtures.make()
    let group = try await fixtures.store.createGroup(AINewGroup(name: "hidden-group"))
    var host = await seedHost(fixtures, exposed: false)
    host.groupID = group.id
    host.groupName = group.name
    await fixtures.store.insertHost(host)
    #expect(try array(try await call(fixtures.executor, "list_groups")).isEmpty)
}

@Test func noToolSetsOrReadsCredentials() async throws {
    let fixtures = TestFixtures.make()
    let created = try await call(fixtures.executor, "create_host", [
        "hostname": "example.com", "password": "hunter2", "private_key": "key-bytes",
    ])
    #expect(!created.isError)
    let object = try object(created)
    #expect(!object.keys.contains("password"))
    #expect(!object.keys.contains("private_key"))
    #expect(!object.keys.contains("has_credentials"))
    let updated = try await call(fixtures.executor, "update_host", [
        "host_id": try #require(object["id"] as? String), "password": "other"])
    #expect(!(updated.isError))
    for descriptor in AIToolExecutor.toolDescriptors() {
        let text = "\(descriptor["name"] ?? "") \(descriptor["inputSchema"] ?? [:])".lowercased()
        #expect(!text.contains("password"))
        #expect(!text.contains("private_key"))
        #expect(!text.contains("passphrase"))
        #expect(!text.contains("secret"))
    }
}

private func connectConfirmEach(_ fixtures: TestFixtures) async throws -> (UUID, UUID) {
    let host = await seedHost(fixtures, policy: .confirmEach)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    return (host.id, try #require(UUID(uuidString: (try object(connected))["session_id"] as? String ?? "")))
}

@Test func confirmEachCommandNeedsApproval() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.gate.setMode(.manual)
    let (_, sessionID) = try await connectConfirmEach(fixtures)
    let first = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "uptime"])
    #expect(!first.isError)
    let awaiting = try object(first)
    #expect(awaiting["status"] as? String == "awaiting_user_approval")
    let approvalID = try #require(awaiting["approval_id"] as? String)
    #expect(awaiting["command"] as? String == "uptime")
    let ran = (await fixtures.sessions.commands(for: sessionID))?.count ?? -1
    #expect(ran == 0)
    await fixtures.gate.resolve(UUID(uuidString: approvalID)!, .allowOnce)
    let second = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "uptime", "approval_id": approvalID])
    #expect(!(second.isError))
    #expect((try object(second))["output"] as? String == "ok")
}

@Test func rejectionStopsTheCommand() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.gate.setMode(.manual)
    let (_, sessionID) = try await connectConfirmEach(fixtures)
    let first = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "rm -rf /"])
    let approvalID = try #require((try object(first))["approval_id"] as? String)
    await fixtures.gate.resolve(UUID(uuidString: approvalID)!, .reject)
    let second = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "rm -rf /", "approval_id": approvalID])
    #expect(second.isError)
    #expect((await fixtures.sessions.commands(for: sessionID))?.isEmpty == true)
}

@Test func allowSessionSkipsLaterApprovals() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.gate.setMode(.manual)
    let (_, sessionID) = try await connectConfirmEach(fixtures)
    let first = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "one"])
    let approvalID = try #require((try object(first))["approval_id"] as? String)
    await fixtures.gate.resolve(UUID(uuidString: approvalID)!, .allowSession)
    _ = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "one", "approval_id": approvalID])
    let direct = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "two"])
    #expect(!(direct.isError))
    #expect((try object(direct))["output"] as? String == "ok")
    await fixtures.gate.waitForRequestCount(1)
    #expect(await fixtures.gate.received.count == 1)
}

@Test func approvalTimeoutFailsClosed() async throws {
    let fixtures = TestFixtures.make(
        executorConfiguration: AIToolExecutor.Configuration(approvalTimeout: 0.2))
    await fixtures.gate.setMode(.manual)
    let (_, sessionID) = try await connectConfirmEach(fixtures)
    let first = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "uptime"])
    let approvalID = try #require((try object(first))["approval_id"] as? String)
    let second = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "uptime", "approval_id": approvalID])
    #expect(second.isError)
    #expect(second.text.contains("imed out"))
    #expect((await fixtures.sessions.commands(for: sessionID))?.isEmpty == true)
}

@Test func hiddenHostAfterConnectIsUnreachable() async throws {
    let fixtures = TestFixtures.make()
    var host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    host.exposedToAI = false
    await fixtures.store.insertHost(host)
    #expect((try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID, "command": "uptime"])).text == "session not found")
}

@Test func sessionsOfHiddenHostsAreNotListed() async throws {
    let fixtures = TestFixtures.make()
    var host = await seedHost(fixtures, policy: .autoRun)
    _ = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    #expect(try array(try await call(fixtures.executor, "list_ssh_sessions")).count == 1)
    host.exposedToAI = false
    await fixtures.store.insertHost(host)
    #expect(try array(try await call(fixtures.executor, "list_ssh_sessions")).isEmpty)
}

@Test func localFileTransferAlwaysNeedsApproval() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.gate.setMode(.manual)
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try Data("disk-bytes".utf8).write(to: URL(fileURLWithPath: path))
    defer { try? FileManager.default.removeItem(atPath: path) }
    let uploaded = try await call(fixtures.executor, "ssh_upload", [
        "session_id": sessionID, "remote_path": "/tmp/x", "local_path": path])
    let approvalID = try #require((try object(uploaded))["approval_id"] as? String)
    await fixtures.gate.waitForRequestCount(1)
    let requests = await fixtures.gate.received
    #expect(requests.count == 1)
    if case .transfer(_, _, let localPath) = requests.first?.kind {
        #expect(localPath == path)
    } else {
        Issue.record("expected transfer request")
    }
    await fixtures.gate.resolve(UUID(uuidString: approvalID)!, .allowOnce)
    let retry = try await call(fixtures.executor, "ssh_upload", [
        "session_id": sessionID, "remote_path": "/tmp/x", "local_path": path,
        "approval_id": approvalID])
    #expect(!(retry.isError))
    #expect((try object(retry))["bytes"] as? Int == 10)
}

@Test func localDownloadAlwaysNeedsApproval() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.gate.setMode(.manual)
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let first = try await call(fixtures.executor, "ssh_download", [
        "session_id": sessionID, "remote_path": "/tmp/x", "local_path": path])
    let approvalID = try #require((try object(first))["approval_id"] as? String)
    await fixtures.gate.resolve(UUID(uuidString: approvalID)!, .allowOnce)
    let retry = try await call(fixtures.executor, "ssh_download", [
        "session_id": sessionID, "remote_path": "/tmp/x", "local_path": path,
        "approval_id": approvalID])
    #expect(!(retry.isError))
    #expect((try object(retry))["saved_to"] as? String == path)
    #expect(FileManager.default.contents(atPath: path) == Data("hello".utf8))
}

@Test func inlineTransfersAreCapped() async throws {
    let fixtures = TestFixtures.make(
        executorConfiguration: AIToolExecutor.Configuration(maxInlineBytes: 16))
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let tooBig = try await call(fixtures.executor, "ssh_upload", [
        "session_id": sessionID, "remote_path": "/tmp/x",
        "content": String(repeating: "a", count: 17)])
    #expect(tooBig.isError)
    #expect(tooBig.text.contains("transfer limit"))
    #expect(try await call(fixtures.executor, "ssh_upload", [
        "session_id": sessionID, "remote_path": "/tmp/x",
        "content": "short", "content_base64": "eA=="]).isError)
    #expect(try await call(fixtures.executor, "ssh_upload", [
        "session_id": sessionID, "remote_path": "/tmp/x",
        "content_base64": "!!!"]).isError)
}

@Test func outputIsCappedWithMarker() async throws {
    let fixtures = TestFixtures.make(
        executorConfiguration: AIToolExecutor.Configuration(maxOutputBytes: 16))
    let host = await seedHost(fixtures, policy: .autoRun)
    await fixtures.sessions.setOutput(AICommandOutput(
        output: String(repeating: "y", count: 100), exitCode: 0))
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let run = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID, "command": "yes"])
    let output = try #require((try object(run))["output"] as? String)
    #expect(output.contains("[output truncated:"))
    #expect(output.utf8.count < 100)
}

@Test func secretsAreRedactedFromOutput() async throws {
    let fixtures = TestFixtures.make(redactor: MappingRedactor(secret: "hunter2"))
    let host = await seedHost(fixtures, policy: .autoRun)
    await fixtures.sessions.setOutput(AICommandOutput(output: "pw hunter2 ok", exitCode: 0))
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let run = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID, "command": "env"])
    let output = try #require((try object(run))["output"] as? String)
    #expect(!output.contains("hunter2"))
    #expect(output.contains("[redacted]"))
}

@Test func commandPassesThroughVerbatim() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require(UUID(uuidString: (try object(connected))["session_id"] as? String ?? ""))
    _ = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID.uuidString, "command": "sudo apt update"])
    #expect((await fixtures.sessions.commands(for: sessionID)) == ["sudo apt update"])
}
