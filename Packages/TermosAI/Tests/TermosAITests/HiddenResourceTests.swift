import Foundation
import Testing

@testable import TermosAI

/// Calls a tool twice, once with a hidden resource and once with a missing one, and checks that
/// the results are identical, that nothing changed and that the app was called exactly once.
private func expectIndistinguishable(
    _ harness: Harness, _ tool: String, hidden: [String: Any], missing: [String: Any],
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    await harness.app.clearLog()
    let before = await harness.app.snapshot()
    let sessionsBefore = await harness.app.sessions.count
    let hiddenResult = try await call(harness, tool, hidden)
    let hiddenLog = await harness.app.log
    await harness.app.clearLog()
    let missingResult = try await call(harness, tool, missing)
    let missingLog = await harness.app.log
    let after = await harness.app.snapshot()
    #expect(hiddenResult == missingResult, sourceLocation: sourceLocation)
    #expect(hiddenResult.isError, sourceLocation: sourceLocation)
    #expect(hiddenLog == missingLog, sourceLocation: sourceLocation)
    #expect(hiddenLog.count == 1, "\(tool) made \(hiddenLog)", sourceLocation: sourceLocation)
    #expect(after.hosts == before.hosts, sourceLocation: sourceLocation)
    #expect(after.groups == before.groups, sourceLocation: sourceLocation)
    #expect(after.forwards == before.forwards, sourceLocation: sourceLocation)
    #expect(await harness.app.sessions.count == sessionsBefore, sourceLocation: sourceLocation)
}

@Test func hostToolsTreatAHiddenHostAsMissing() async throws {
    let harness = Harness.make()
    let hidden = await harness.app.addHost(label: "secret", exposed: false)
    let missing = UUID()
    func id(_ host: UUID) -> [String: Any] { ["host_id": host.uuidString] }
    try await expectIndistinguishable(harness, "get_host", hidden: id(hidden.id), missing: id(missing))
    try await expectIndistinguishable(
        harness, "update_host", hidden: id(hidden.id).merging(["label": "x"]) { $1 },
        missing: id(missing).merging(["label": "x"]) { $1 })
    try await expectIndistinguishable(harness, "delete_host", hidden: id(hidden.id), missing: id(missing))
    try await expectIndistinguishable(
        harness, "move_host", hidden: id(hidden.id).merging(["group_id": ""]) { $1 },
        missing: id(missing).merging(["group_id": ""]) { $1 })
    try await expectIndistinguishable(harness, "ssh_connect", hidden: id(hidden.id), missing: id(missing))
}

@Test func movingAHiddenHostDoesNotChangeItsGroup() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup(name: "mine", assignable: true)
    let hidden = await harness.app.addHost(exposed: false, group: group.id)
    _ = try await call(harness, "move_host", ["host_id": hidden.id.uuidString, "group_id": ""])
    #expect(await harness.app.snapshot().hosts[hidden.id]?.groupID == group.id)
}

@Test func groupToolsTreatAHiddenGroupAsMissing() async throws {
    let harness = Harness.make()
    let visibleHost = await harness.app.addHost()
    let hiddenGroup = await harness.app.addGroup(name: "hidden")
    await harness.app.addHost(label: "member", exposed: false, group: hiddenGroup.id)
    let missing = UUID()
    try await expectIndistinguishable(
        harness, "move_host",
        hidden: ["host_id": visibleHost.id.uuidString, "group_id": hiddenGroup.id.uuidString],
        missing: ["host_id": visibleHost.id.uuidString, "group_id": missing.uuidString])
    try await expectIndistinguishable(
        harness, "update_host",
        hidden: ["host_id": visibleHost.id.uuidString, "group_id": hiddenGroup.id.uuidString],
        missing: ["host_id": visibleHost.id.uuidString, "group_id": missing.uuidString])
    try await expectIndistinguishable(
        harness, "create_host",
        hidden: ["hostname": "h", "group_id": hiddenGroup.id.uuidString],
        missing: ["hostname": "h", "group_id": missing.uuidString])
    try await expectIndistinguishable(
        harness, "delete_group", hidden: ["group_id": hiddenGroup.id.uuidString],
        missing: ["group_id": missing.uuidString])
}

@Test func aGroupStopsBeingAssignableWhenItsLastVisibleHostIsHidden() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup(name: "g")
    let member = await harness.app.addHost(label: "member", group: group.id)
    let mover = await harness.app.addHost(label: "mover")
    let arguments = ["host_id": mover.id.uuidString, "group_id": group.id.uuidString]
    #expect(!(try await call(harness, "move_host", arguments)).isError)
    #expect(!(try await call(harness, "move_host", ["host_id": mover.id.uuidString, "group_id": ""])).isError)
    await harness.app.setExposed(member.id, false)
    let result = try await call(harness, "move_host", arguments)
    #expect(result.text == "group not found")
    #expect(await harness.app.snapshot().hosts[mover.id]?.groupID == nil)
    #expect(try array(try await call(harness, "list_groups")).isEmpty)
}

@Test func aNewGroupIsAssignableButAPreexistingHiddenOneIsNot() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let preexisting = await harness.app.addGroup(name: "old")
    let created = try object(try await call(harness, "create_group", ["name": "new"]))
    #expect(!(try await call(harness, "move_host", [
        "host_id": host.id.uuidString, "group_id": created["id"] as? String ?? ""])).isError)
    #expect(try await call(harness, "move_host", [
        "host_id": host.id.uuidString, "group_id": preexisting.id.uuidString]).text == "group not found")
}

@Test func deletingAMixedGroupKeepsItsHiddenMembers() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup(name: "mixed")
    let visible = await harness.app.addHost(label: "visible", group: group.id)
    let hidden = await harness.app.addHost(label: "hidden", exposed: false, group: group.id)
    #expect(!(try await call(harness, "delete_group", ["group_id": group.id.uuidString])).isError)
    let hosts = await harness.app.snapshot().hosts
    #expect(hosts[visible.id]?.groupID == nil)
    #expect(hosts[hidden.id]?.groupID == group.id)
    #expect(try await call(harness, "delete_group", ["group_id": group.id.uuidString]).text == "group not found")
}

@Test func forwardToolsTreatAForwardOfAHiddenHostAsMissing() async throws {
    let harness = Harness.make()
    let hiddenHost = await harness.app.addHost(exposed: false)
    let forward = await harness.app.addForward(host: hiddenHost.id)
    let missing = UUID()
    try await expectIndistinguishable(
        harness, "delete_port_forward", hidden: ["forward_id": forward.id.uuidString],
        missing: ["forward_id": missing.uuidString])
    try await expectIndistinguishable(
        harness, "set_port_forward_enabled",
        hidden: ["forward_id": forward.id.uuidString, "enabled": true],
        missing: ["forward_id": missing.uuidString, "enabled": true])
    let rules: [[String: Any]] = [["listen_port": 1, "dest_port": 2]]
    try await expectIndistinguishable(
        harness, "create_port_forward",
        hidden: ["direction": "local_to_remote", "host_id": hiddenHost.id.uuidString, "rules": rules],
        missing: ["direction": "local_to_remote", "host_id": missing.uuidString, "rules": rules])
    #expect(try array(try await call(harness, "list_port_forwards")).isEmpty)
}

@Test func sessionToolsTreatASessionOfAHiddenHostAsMissing() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session(policy: .autoRun)
    let live = await harness.app.openSession(host: host.id)
    await harness.app.setExposed(host.id, false)
    let missing = UUID()
    func run(_ id: UUID) -> [String: Any] { ["session_id": id.uuidString, "command": "uptime"] }
    try await expectIndistinguishable(harness, "ssh_run", hidden: run(session), missing: run(missing))
    try await expectIndistinguishable(
        harness, "ssh_upload",
        hidden: ["session_id": live.uuidString, "remote_path": "/tmp/x", "content": "a"],
        missing: ["session_id": missing.uuidString, "remote_path": "/tmp/x", "content": "a"])
    try await expectIndistinguishable(
        harness, "ssh_download",
        hidden: ["session_id": live.uuidString, "remote_path": "/tmp/x"],
        missing: ["session_id": missing.uuidString, "remote_path": "/tmp/x"])
    try await expectIndistinguishable(
        harness, "ssh_disconnect", hidden: ["session_id": session.uuidString],
        missing: ["session_id": missing.uuidString])
    #expect(try array(try await call(harness, "list_ssh_sessions")).isEmpty)
}

@Test func disconnectingASessionThatIsAlreadyGoneIsNotASuccess() async throws {
    let harness = Harness.make()
    let (_, session) = await harness.session(policy: .autoRun)
    #expect(!(try await call(harness, "ssh_disconnect", ["session_id": session.uuidString])).isError)
    #expect(try await call(harness, "ssh_disconnect", ["session_id": session.uuidString]).text == "session not found")
}

@Test func hidingAHostRevokesItsPendingApprovalsAndGrants() async throws {
    let harness = Harness.make()
    let (host, session) = await harness.session()
    let first = try approvalID(try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "one"]))
    await harness.gate.waitForRequests(1)
    _ = try approvalID(try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "two"]))
    await harness.gate.waitForRequests(2)
    await harness.gate.resolve(first, .allowSession)
    await harness.executor.revoke(hostID: host.id)
    await harness.gate.waitForCancellations(1)
    #expect(await harness.executor.broker.pendingCount == 0)
    #expect(await harness.executor.broker.grantCount == 0)
}
