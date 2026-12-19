import Foundation
import Testing

@testable import TermosAI

@Test func listHostsReturnsTheVisibleHostsSortedByLabel() async throws {
    let harness = Harness.make()
    await harness.app.addHost(label: "b")
    await harness.app.addHost(label: "a")
    await harness.app.addHost(label: "hidden", exposed: false)
    let hosts = try array(try await call(harness, "list_hosts"))
    #expect(hosts.compactMap { $0["label"] as? String } == ["a", "b"])
}

@Test func getHostReturnsDetailsWithoutCredentialFields() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let fields = try object(try await call(harness, "get_host", ["host_id": host.id.uuidString]))
    #expect(fields["hostname"] as? String == "example.com")
    #expect(fields["port"] as? Int == 22)
    #expect(fields["os"] as? String == "unknown")
    #expect(fields["command_policy"] as? String == "confirm_each")
    #expect(fields["platform"] as? String == "unknown")
    #expect(fields["shell"] as? String == "unknown")
    #expect(Set(fields.keys) == [
        "id", "label", "hostname", "port", "username", "auth_method", "group_id", "group", "section_id", "section",
        "os", "command_policy", "platform", "shell",
    ])
    #expect(fields["auth_method"] as? String == "ask")
}

@Test func hostsNameTheirPlatformAndShell() async throws {
    let harness = Harness.make()
    let windows = await harness.app.addHost(label: "a", os: "Windows 11 Pro 24H2", platform: .windows(.powershell))
    await harness.app.addHost(label: "b", os: "Windows Server 2022", platform: .windows(nil))
    await harness.app.addHost(label: "c", os: "Ubuntu 24.04", platform: .posix)
    let fields = try object(try await call(harness, "get_host", ["host_id": windows.id.uuidString]))
    #expect(fields["os"] as? String == "Windows 11 Pro 24H2")
    #expect(fields["platform"] as? String == "windows")
    #expect(fields["shell"] as? String == "powershell")
    let hosts = try array(try await call(harness, "list_hosts"))
    #expect(hosts.compactMap { $0["shell"] as? String } == ["powershell", "unknown", "posix"])
    #expect(hosts.compactMap { $0["platform"] as? String } == ["windows", "windows", "posix"])
}

@Test func windowsSessionsTellTheAgentWhichShellRunsCommands() async throws {
    let harness = Harness.make()
    await harness.app.configure {
        $0.sessionPlatform = .windows(.cmd)
        $0.sessionOS = "Windows 11 Pro 24H2"
        $0.exitCode = 1
    }
    let host = await harness.app.addHost(policy: .autoRun)
    let connected = try object(try await call(harness, "ssh_connect", ["host_id": host.id.uuidString]))
    #expect(connected["platform"] as? String == "windows")
    #expect(connected["shell"] as? String == "cmd")
    #expect(connected["os"] as? String == "Windows 11 Pro 24H2")
    let sessionID = try #require(connected["session_id"] as? String)
    let result = try await call(harness, "ssh_run", ["session_id": sessionID, "command": "ls -la"])
    #expect(result.isError)
    let run = try object(result)
    #expect(run["shell"] as? String == "cmd")
    #expect(run["platform"] as? String == "windows")
    let sessions = try array(try await call(harness, "list_ssh_sessions"))
    #expect(sessions.first?["shell"] as? String == "cmd")
}

@Test func posixRunResultsKeepTheirFields() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.sessionPlatform = .posix }
    let (_, session) = await harness.session(policy: .autoRun)
    let run = try object(try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "uptime"]))
    #expect(Set(run.keys) == ["output", "is_error", "exit_code"])
}

@Test func sudoPrimingOnWindowsFailsBeforeApprovalAndRun() async throws {
    let harness = Harness.make()
    await harness.app.configure {
        $0.sessionPlatform = .windows(.powershell)
        $0.offersSudoPriming = true
    }
    let (_, session) = await harness.session(policy: .confirmEach)
    let result = try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "sudo whoami"])
    #expect(result.isError)
    #expect(result.text == AIServiceFailure.sudoUnsupported.message)
    #expect(await harness.app.log.contains("run") == false)
    #expect(await harness.gate.received.isEmpty)
}

@Test func createHostUsesDefaultsAndReportsThatItIsNotExposed() async throws {
    let harness = Harness.make()
    let created = try object(try await call(harness, "create_host", ["hostname": "example.com"]))
    #expect(created["port"] as? Int == 22)
    #expect(created["label"] as? String == "")
    #expect(created["exposed_to_ai"] as? Bool == false)
    let id = try #require(created["id"] as? String)
    #expect(try await call(harness, "get_host", ["host_id": id]).text == "host not found")
}

@Test func createHostRejectsCredentialShapedArgumentsWithoutCreatingAnything() async throws {
    let harness = Harness.make()
    for name in ["password", "private_key", "passphrase", "sudo_password", "secret"] {
        let outcome = try await callOutcome(harness, "create_host", ["hostname": "h", name: "x"])
        #expect(outcome == .invalidParams("unknown argument '\(name)'"))
    }
    #expect(await harness.app.snapshot().hosts.isEmpty)
    #expect(await harness.app.log.isEmpty)
}

@Test func createHostPlacesTheHostInAnAssignableGroup() async throws {
    let harness = Harness.make()
    let group = try object(try await call(harness, "create_group", ["name": "work"]))
    let groupID = try #require(group["id"] as? String)
    let host = try object(try await call(harness, "create_host", [
        "hostname": "h", "group_id": groupID]))
    #expect(host["group_id"] as? String == groupID)
    #expect(host["group"] as? String == "work")
}

@Test func updateHostEditsFields() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let fields = try object(try await call(harness, "update_host", [
        "host_id": host.id.uuidString, "label": "renamed", "port": 2222, "os": "Ubuntu"]))
    #expect(fields["label"] as? String == "renamed")
    #expect(fields["port"] as? Int == 2222)
    #expect(fields["os"] as? String == "Ubuntu")
}

@Test func createHostTakesAMethodWithoutASecret() async throws {
    let harness = Harness.make()
    let created = try object(try await call(harness, "create_host", ["hostname": "h", "auth_method": "agent"]))
    #expect(created["auth_method"] as? String == "agent")
    for method in ["password", "key"] {
        let outcome = try await callOutcome(harness, "create_host", ["hostname": "h", "auth_method": method])
        guard case .invalidParams = outcome else { Issue.record("\(method) was accepted"); continue }
    }
    #expect(await harness.app.snapshot().hosts.count == 1)
}

@Test func updateHostLeavesASavedLoginToTheUser() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost(authMethod: .password)
    let refused = try await call(harness, "update_host", ["host_id": host.id.uuidString, "auth_method": "agent"])
    #expect(refused.isError)
    #expect(refused.text.contains("in the app"))

    let moved = try object(try await call(harness, "update_host", [
        "host_id": host.id.uuidString, "hostname": "other.example.com", "auth_method": "agent"]))
    #expect(moved["auth_method"] as? String == "agent")

    let plain = await harness.app.addHost(label: "plain")
    let changed = try object(try await call(harness, "update_host", ["host_id": plain.id.uuidString, "auth_method": "agent"]))
    #expect(changed["auth_method"] as? String == "agent")
}

@Test func updateHostRejectsBadPortWithoutCallingTheApp() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let outcome = try await callOutcome(harness, "update_host", [
        "host_id": host.id.uuidString, "port": -1])
    guard case .invalidParams = outcome else { Issue.record("expected invalid params"); return }
    #expect(await harness.app.log.isEmpty)
}

@Test func hostEditKnowsWhenTheEndpointChanges() {
    let host = AIHost(label: "host", hostname: "example.com", port: 22, username: "ssh")
    #expect(AIHostEdit(hostname: "x").changesEndpoint(of: host))
    #expect(AIHostEdit(port: 1).changesEndpoint(of: host))
    #expect(AIHostEdit(username: "u").changesEndpoint(of: host))
    #expect(!AIHostEdit(hostname: "example.com", port: 22, username: "ssh").changesEndpoint(of: host))
    #expect(!AIHostEdit(label: "l", group: .ungroup, operatingSystem: "o").changesEndpoint(of: host))
}

@Test func deleteHostRemovesIt() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    #expect(!(try await call(harness, "delete_host", ["host_id": host.id.uuidString])).isError)
    #expect(try await call(harness, "get_host", ["host_id": host.id.uuidString]).isError)
}

@Test func moveHostAssignsAndClearsTheGroup() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let group = try object(try await call(harness, "create_group", ["name": "work"]))
    let groupID = try #require(group["id"] as? String)
    let moved = try object(try await call(harness, "move_host", [
        "host_id": host.id.uuidString, "group_id": groupID]))
    #expect(moved["group_id"] as? String == groupID)
    let cleared = try object(try await call(harness, "move_host", [
        "host_id": host.id.uuidString, "group_id": ""]))
    #expect(cleared["group_id"] is NSNull)
}

@Test func moveHostWithoutAGroupUngroupsTheHost() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup()
    let host = await harness.app.addHost(group: group.id)
    let moved = try object(try await call(harness, "move_host", ["host_id": host.id.uuidString]))
    #expect(moved["group_id"] is NSNull)
}

@Test func groupListCountsVisibleHostsOnly() async throws {
    let harness = Harness.make()
    let group = await harness.app.addGroup(name: "work")
    await harness.app.addHost(label: "a", group: group.id)
    await harness.app.addHost(label: "b", group: group.id)
    await harness.app.addHost(label: "hidden", exposed: false, group: group.id)
    let groups = try array(try await call(harness, "list_groups"))
    #expect(groups.count == 1)
    #expect(groups.first?["host_count"] as? Int == 2)
}

@Test func createGroupRejectsBlankNames() async throws {
    let harness = Harness.make()
    for name in ["  ", ""] {
        guard case .invalidParams = try await callOutcome(harness, "create_group", ["name": name]) else {
            Issue.record("expected invalid params"); continue
        }
    }
    guard case .invalidParams = try await callOutcome(harness, "create_group", [:]) else {
        Issue.record("expected invalid params"); return
    }
}

@Test func deleteGroupUngroupsVisibleHosts() async throws {
    let harness = Harness.make()
    let group = try object(try await call(harness, "create_group", ["name": "work"]))
    let groupID = try #require(group["id"] as? String)
    let host = await harness.app.addHost(group: UUID(uuidString: groupID))
    #expect(!(try await call(harness, "delete_group", ["group_id": groupID])).isError)
    let fetched = try object(try await call(harness, "get_host", ["host_id": host.id.uuidString]))
    #expect(fetched["group_id"] is NSNull)
}

@Test func forwardLifecycle() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let created = try object(try await call(harness, "create_port_forward", [
        "name": "db", "direction": "local_to_remote", "host_id": host.id.uuidString,
        "rules": [["listen_port": 5432, "dest_host": "db", "dest_port": 5432], ["listen_port": 1, "dest_port": 2]],
    ]))
    let forwardID = try #require(created["id"] as? String)
    let rules = try #require(created["rules"] as? [[String: Any]])
    #expect(rules.last?["dest_host"] as? String == "localhost")
    #expect(try array(try await call(harness, "list_port_forwards")).count == 1)
    let toggled = try object(try await call(harness, "set_port_forward_enabled", [
        "forward_id": forwardID, "enabled": true]))
    #expect(toggled["enabled"] as? Bool == true)
    #expect(!(try await call(harness, "delete_port_forward", ["forward_id": forwardID])).isError)
    #expect(try array(try await call(harness, "list_port_forwards")).isEmpty)
}

@Test func remoteToLocalForwardsDefaultTheDestinationToLoopback() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let created = try object(try await call(harness, "create_port_forward", [
        "direction": "remote_to_local", "host_id": host.id.uuidString,
        "rules": [["listen_port": 80, "dest_port": 8080]],
    ]))
    let rules = try #require(created["rules"] as? [[String: Any]])
    #expect(rules.first?["dest_host"] as? String == "127.0.0.1")
}

@Test func forwardArgumentsAreValidatedBeforeAnyCall() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost()
    let base: [String: Any] = [
        "direction": "local_to_remote", "host_id": host.id.uuidString,
        "rules": [["listen_port": 5432, "dest_port": 5432]],
    ]
    for change: [String: Any] in [
        ["direction": "sideways"], ["rules": []], ["rules": [["listen_port": 0, "dest_port": 1]]],
        ["rules": [["listen_port": "1", "dest_port": 1]]],
    ] {
        guard case .invalidParams = try await callOutcome(
            harness, "create_port_forward", base.merging(change) { _, new in new }) else {
            Issue.record("expected invalid params for \(change)"); continue
        }
    }
    #expect(await harness.app.log.isEmpty)
    #expect(try await call(harness, "create_port_forward", base.merging(["host_id": UUID().uuidString]) { _, new in new }).text == "host not found")
}

@Test func sessionLifecycleOnAnAutoRunHost() async throws {
    let harness = Harness.make()
    let host = await harness.app.addHost(policy: .autoRun)
    let connected = try object(try await call(harness, "ssh_connect", ["host_id": host.id.uuidString]))
    let sessionID = try #require(connected["session_id"] as? String)
    #expect(connected["connected"] as? Bool == true)
    let run = try object(try await call(harness, "ssh_run", ["session_id": sessionID, "command": "uptime"]))
    #expect(run["output"] as? String == "ok")
    #expect(run["exit_code"] as? Int == 0)
    #expect(run["is_error"] as? Bool == false)
    #expect(try array(try await call(harness, "list_ssh_sessions")).count == 1)
    #expect(!(try await call(harness, "ssh_disconnect", ["session_id": sessionID])).isError)
    #expect(try array(try await call(harness, "list_ssh_sessions")).isEmpty)
}

@Test func nonZeroExitIsAnErrorResult() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.exitCode = 3 }
    let (_, session) = await harness.session(policy: .autoRun)
    let result = try await call(harness, "ssh_run", ["session_id": session.uuidString, "command": "false"])
    #expect(result.isError)
    #expect(try object(result)["exit_code"] as? Int == 3)
}

@Test func connectFailureReportsOnlyAFixedCategory() async throws {
    let harness = Harness.make()
    await harness.app.configure { $0.connectFailure = .authenticationFailed }
    let host = await harness.app.addHost(policy: .autoRun)
    let result = try await call(harness, "ssh_connect", ["host_id": host.id.uuidString])
    #expect(result.isError)
    let fields = try object(result)
    #expect(fields["connected"] as? Bool == false)
    #expect(fields["state"] as? String == "failed")
    #expect(fields["reason"] as? String == "authentication_failed")
    #expect(fields["error"] as? String == AIServiceFailure.authenticationFailed.message)
}

@Test func unknownToolsAreInvalidParams() async throws {
    let harness = Harness.make()
    #expect(try await callOutcome(harness, "nope") == .invalidParams("Unknown tool: nope"))
}

@Test func catalogueMatchesTheDispatcher() async throws {
    let harness = Harness.make()
    for schema in AIToolCatalogue.schemas {
        let outcome = await harness.executor.call(name: schema.name, arguments: ["bogus": 1])
        #expect(outcome == .invalidParams("unknown argument 'bogus'"))
    }
}

@Test func listingsReturnABoundedPageWithAContinuationOffset() async throws {
    let harness = Harness.make()
    for index in 0..<105 { await harness.app.addHost(label: String(format: "%03d", index)) }
    let first = try object(try await call(harness, "list_hosts"))
    #expect((first["items"] as? [[String: Any]])?.count == 100)
    #expect(first["truncated"] as? Bool == true)
    #expect(first["next_offset"] as? Int == 100)
    let last = try object(try await call(harness, "list_hosts", ["offset": 100, "limit": 10]))
    #expect((last["items"] as? [[String: Any]])?.count == 5)
    #expect(last["truncated"] as? Bool == false)
    #expect(last["next_offset"] is NSNull)
}
