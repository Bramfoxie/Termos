import Foundation
import Testing

@testable import TermosAI

@Test func listHostsShowsOnlyVisible() async throws {
    let fixtures = TestFixtures.make()
    _ = await seedHost(fixtures, label: "visible")
    _ = await seedHost(fixtures, label: "hidden", exposed: false)
    let result = try await call(fixtures.executor, "list_hosts")
    #expect(!result.isError)
    let hosts = try array(result)
    #expect(hosts.count == 1)
    #expect(hosts.first?["label"] as? String == "visible")
}

@Test func getHostReturnsDetails() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let result = try await call(fixtures.executor, "get_host", ["host_id": host.id.uuidString])
    #expect(!result.isError)
    let object = try object(result)
    #expect(object["hostname"] as? String == "example.com")
    #expect(object["port"] as? Int == 22)
}

@Test func getHostRequiresID() async throws {
    let fixtures = TestFixtures.make()
    let result = try await call(fixtures.executor, "get_host")
    #expect(result.isError)
}

@Test func createHostDefaultsPort() async throws {
    let fixtures = TestFixtures.make()
    let result = try await call(fixtures.executor, "create_host", ["hostname": "example.com"])
    #expect(!result.isError)
    let object = try object(result)
    #expect(object["port"] as? Int == 22)
    #expect(object["label"] as? String == "")
}

@Test func createHostRejectsBadInput() async throws {
    let fixtures = TestFixtures.make()
    #expect(try await call(fixtures.executor, "create_host", [:]).isError)
    #expect(try await call(fixtures.executor, "create_host", ["hostname": "bad\0host"]).isError)
    #expect(try await call(fixtures.executor, "create_host", ["hostname": "ok", "port": 0]).isError)
    #expect(try await call(fixtures.executor, "create_host", ["hostname": "ok", "port": 70000]).isError)
    #expect(try await call(fixtures.executor, "create_host", ["hostname": "ok", "port": true]).isError)
}

@Test func updateHostEditsFields() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let result = try await call(fixtures.executor, "update_host", [
        "host_id": host.id.uuidString, "label": "renamed", "port": 2222, "os": "Ubuntu",
    ])
    #expect(!result.isError)
    let object = try object(result)
    #expect(object["label"] as? String == "renamed")
    #expect(object["port"] as? Int == 2222)
    #expect(object["os"] as? String == "Ubuntu")
}

@Test func updateHostRejectsBadPort() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let result = try await call(
        fixtures.executor, "update_host", ["host_id": host.id.uuidString, "port": -1])
    #expect(result.isError)
}

@Test func deleteHostRemovesIt() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    #expect(!(try await call(fixtures.executor, "delete_host", ["host_id": host.id.uuidString])).isError)
    #expect(try await call(fixtures.executor, "get_host", ["host_id": host.id.uuidString]).isError)
}

@Test func moveHostAssignsGroup() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let created = try await call(fixtures.executor, "create_group", ["name": "work"])
    let groupID = try #require((try object(created))["id"] as? String)
    let moved = try await call(fixtures.executor, "move_host", [
        "host_id": host.id.uuidString, "group_id": groupID])
    #expect(!(moved.isError))
    #expect((try object(moved))["group_id"] as? String == groupID)
    let ungrouped = try await call(fixtures.executor, "move_host", [
        "host_id": host.id.uuidString, "group_id": ""])
    #expect((try object(ungrouped))["group_id"] is NSNull)
}

@Test func moveHostRejectsUnknownGroup() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let result = try await call(fixtures.executor, "move_host", [
        "host_id": host.id.uuidString, "group_id": UUID().uuidString])
    #expect(result.isError)
}

@Test func groupsListCountsVisibleHosts() async throws {
    let fixtures = TestFixtures.make()
    let created = try await call(fixtures.executor, "create_group", ["name": "work"])
    let groupID = try #require((try object(created))["id"] as? String)
    _ = await seedHost(fixtures, label: "a")
    let host = await seedHost(fixtures, label: "b")
    _ = try await call(fixtures.executor, "move_host", [
        "host_id": host.id.uuidString, "group_id": groupID])
    let full = try await call(fixtures.executor, "list_groups")
    let groups = try array(full)
    #expect(groups.count == 1)
    #expect(groups.first?["host_count"] as? Int == 1)
}

@Test func createGroupRejectsEmptyName() async throws {
    let fixtures = TestFixtures.make()
    #expect(try await call(fixtures.executor, "create_group", ["name": "  "]).isError)
    #expect(try await call(fixtures.executor, "create_group", [:]).isError)
}

@Test func deleteGroupUngroupsHosts() async throws {
    let fixtures = TestFixtures.make()
    let created = try await call(fixtures.executor, "create_group", ["name": "work"])
    let groupID = try #require((try object(created))["id"] as? String)
    let host = await seedHost(fixtures)
    _ = try await call(fixtures.executor, "move_host", [
        "host_id": host.id.uuidString, "group_id": groupID])
    #expect(!(try await call(fixtures.executor, "delete_group", ["group_id": groupID])).isError)
    let fetched = try await call(fixtures.executor, "get_host", ["host_id": host.id.uuidString])
    #expect((try object(fetched))["group_id"] is NSNull)
}

@Test func forwardCRUD() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let created = try await call(fixtures.executor, "create_port_forward", [
        "name": "db", "direction": "local_to_remote", "host_id": host.id.uuidString,
        "rules": [["listen_port": 5432, "dest_host": "db", "dest_port": 5432]],
    ])
    #expect(!created.isError)
    let forward = try object(created)
    let forwardID = try #require(forward["id"] as? String)
    #expect(forward["direction"] as? String == "local_to_remote")
    let listed = try array(try await call(fixtures.executor, "list_port_forwards"))
    #expect(listed.count == 1)
    let toggled = try await call(fixtures.executor, "set_port_forward_enabled", [
        "forward_id": forwardID, "enabled": true])
    #expect((try object(toggled))["enabled"] as? Bool == true)
    #expect(!(try await call(
        fixtures.executor, "delete_port_forward", ["forward_id": forwardID])).isError)
    #expect(try array(try await call(fixtures.executor, "list_port_forwards")).isEmpty)
}

@Test func forwardValidation() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures)
    let base: [String: Any] = [
        "direction": "local_to_remote", "host_id": host.id.uuidString,
        "rules": [["listen_port": 5432, "dest_port": 5432]],
    ]
    #expect(try await call(fixtures.executor, "create_port_forward", base
        .merging(["direction": "sideways"]) { _, new in new }).isError)
    #expect(try await call(fixtures.executor, "create_port_forward", base
        .merging(["rules": []]) { _, new in new }).isError)
    #expect(try await call(fixtures.executor, "create_port_forward", base
        .merging(["rules": [["listen_port": 0, "dest_port": 5432]]]) { _, new in new }).isError)
    #expect(try await call(fixtures.executor, "create_port_forward", base
        .merging(["host_id": UUID().uuidString]) { _, new in new }).isError)
    let created = try await call(fixtures.executor, "create_port_forward", base)
    let forwardID = try #require((try object(created))["id"] as? String)
    #expect(try await call(fixtures.executor, "set_port_forward_enabled", [
        "forward_id": forwardID, "enabled": 1]).isError)
    #expect(try await call(fixtures.executor, "set_port_forward_enabled", [
        "forward_id": forwardID, "enabled": "true"]).isError)
}

@Test func sessionsConnectRunDisconnect() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.gate.setMode(.auto(.allowOnce))
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    #expect(!connected.isError)
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let run = try await call(fixtures.executor, "ssh_run", [
        "session_id": sessionID, "command": "uptime"])
    #expect(!run.isError)
    let output = try object(run)
    #expect(output["output"] as? String == "ok")
    #expect(output["exit_code"] as? Int == 0)
    let listed = try array(try await call(fixtures.executor, "list_ssh_sessions"))
    #expect(listed.count == 1)
    #expect(!(try await call(
        fixtures.executor, "ssh_disconnect", ["session_id": sessionID])).isError)
    #expect(try array(try await call(fixtures.executor, "list_ssh_sessions")).isEmpty)
}

@Test func connectReportsFailure() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.sessions.setConnectError("refused")
    let host = await seedHost(fixtures, policy: .autoRun)
    let result = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    #expect(result.isError)
}

@Test func inlineUploadAndDownload() async throws {
    let fixtures = TestFixtures.make()
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let uploaded = try await call(fixtures.executor, "ssh_upload", [
        "session_id": sessionID, "remote_path": "/tmp/a.txt", "content": "data"])
    #expect(!(uploaded.isError))
    #expect((try object(uploaded))["bytes"] as? Int == 4)
    let downloaded = try await call(fixtures.executor, "ssh_download", [
        "session_id": sessionID, "remote_path": "/tmp/a.txt"])
    let body = try object(downloaded)
    #expect(body["content"] as? String == "hello")
    #expect(body["encoding"] as? String == "utf8")
}

@Test func downloadFallsBackToBase64() async throws {
    let fixtures = TestFixtures.make()
    await fixtures.sessions.setDownloadBytes([0, 1, 2, 255])
    let host = await seedHost(fixtures, policy: .autoRun)
    let connected = try await call(fixtures.executor, "ssh_connect", ["host_id": host.id.uuidString])
    let sessionID = try #require((try object(connected))["session_id"] as? String)
    let downloaded = try await call(fixtures.executor, "ssh_download", [
        "session_id": sessionID, "remote_path": "/tmp/blob"])
    let body = try object(downloaded)
    #expect(body["encoding"] as? String == "base64")
    #expect(body["content_base64"] as? String == Data([0, 1, 2, 255]).base64EncodedString())
}

@Test func eachToolHasSchema() {
    for descriptor in AIToolExecutor.toolDescriptors() {
        guard let schema = descriptor["inputSchema"] as? [String: Any] else {
            Issue.record("missing schema for \(descriptor["name"] ?? "?")")
            continue
        }
        #expect(schema["type"] as? String == "object")
    }
}
