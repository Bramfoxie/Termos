import Foundation
import TermosAI
import TermosSession
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

/// Agent authority over routes: jump hosts, endpoint edits, forward starts and output redaction.
@MainActor
@Suite("AI routes", .removesDefaultsSuites, .serialized)
struct AIRouteTests {
    @Test func hiddenJumpHostBlocksAgentConnections() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1", password: "bastion-secret", visible: false)
        let target = try await rig.host("internal", hostname: "10.0.0.2")
        try await rig.edit(target) { $0.jumpHostID = bastion.id }

        let result = try await rig.client.call("ssh_connect", ["host_id": target.id.uuidString])

        #expect(result.isError)
        #expect(rig.transport.deliveries.get().isEmpty)
        #expect(rig.center.sessions.sessions.isEmpty)
        await rig.stop()
    }

    @Test func hidingAJumpHostEndsAgentSessionsThroughIt() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1")
        let target = try await rig.host("internal", hostname: "10.0.0.2")
        try await rig.edit(target) { $0.jumpHostID = bastion.id }
        let session = try await rig.connect(target)

        try await rig.edit(bastion) { $0.aiVisible = false }

        #expect(await eventually { rig.center.sessions.session(session) == nil })
        #expect(try await rig.run(session, "true").isError)
        await rig.stop()
    }

    @Test func endpointEditRevokesTheSessionAndItsApprovals() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", hostname: "10.0.0.5", confirmation: .alwaysConfirm)
        rig.transport.trust("10.0.0.9")
        let session = try await rig.connect(host)
        let first = try await rig.run(session, "rm -rf /srv/cache")
        let approval = try #require(first.string("approval_id"))
        let id = try #require(UUID(uuidString: approval))
        try #require(await eventually { rig.approvals.card(id) != nil })

        try await rig.edit(host) { $0.hostname = "10.0.0.9" }

        #expect(await eventually { rig.center.sessions.session(session) == nil })
        #expect(rig.approvals.card(id) == nil)
        #expect(try await rig.run(session, "rm -rf /srv/cache", approval: approval).isError)
        #expect(rig.transport.connections.get().allSatisfy { $0.streams.get().isEmpty })
        await rig.stop()
    }

    @Test func storedEnabledFlagDoesNotSkipTheForwardCard() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let forward = try await rig.environment.forwards.create(NewForward(
            name: "db", hostID: host.id, kind: .local,
            rules: [ForwardRule(listenPort: 15432, destinationHost: "db", destinationPort: 5432)],
            enabled: true, autoStart: .never))
        #expect(rig.environment.sessions.forwards.state(of: forward.id) == .inactive)

        let enabling = Task {
            try await rig.client.call("set_port_forward_enabled", ["forward_id": forward.id.uuidString, "enabled": true])
        }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        rig.approvals.decide(card.id, .reject)

        #expect(try await enabling.value.isError)
        #expect(rig.environment.sessions.forwards.state(of: forward.id) == .inactive)
        #expect(rig.transport.connections.get().allSatisfy { $0.forwards.get().isEmpty })
        await rig.stop()
    }

    private func isTurnedOff(_ rig: AIRig, _ id: UUID) async -> Bool {
        for _ in 0..<200 {
            if (try? await rig.environment.forwards.get(id))?.enabled == false { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func startForward(_ rig: AIRig, confirmation: HostCommandConfirmation, port: Int) async throws -> UUID {
        let host = try await rig.host("web", confirmation: confirmation)
        let id = try await AIAccessTests.forward(rig, host, port: port)
        let asks = AIPolicy.commandPolicy(host, defaults: rig.center.defaults) == .confirmEach
        let enabling = Task {
            try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])
        }
        if asks {
            #expect(await eventually { rig.approvals.pending.count == 1 })
            rig.approvals.decide(try #require(rig.approvals.pending.first).id, .allowOnce)
        }
        #expect(try await enabling.value.isError == false)
        #expect(await eventually { rig.environment.sessions.forwards.state(of: id).isRunning })
        return id
    }

    @Test func anAgentForwardOutlivesATokenChangeAndQuit() async throws {
        let rig = try await AIRig.make()
        let id = try await startForward(rig, confirmation: .neverConfirm, port: 15441)

        _ = try await rig.center.rotateToken()
        #expect(rig.environment.sessions.forwards.state(of: id).isRunning)
        await rig.center.shutdown()
        // Disabling is written to the store from a task of its own.
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await rig.environment.forwards.get(id).enabled)
        #expect(rig.environment.sessions.forwards.state(of: id).isRunning)
        await rig.stop()
    }

    @Test func turningAIAccessOffDisablesAgentForwards() async throws {
        let rig = try await AIRig.make()
        let id = try await startForward(rig, confirmation: .neverConfirm, port: 15442)

        await rig.center.configurationChanged(enabled: false, port: rig.client.port)

        #expect(rig.environment.sessions.forwards.state(of: id) == .inactive)
        #expect(await isTurnedOff(rig, id))
        await rig.stop()
    }

    @Test func onlyAStricterDefaultStopsAnAgentForward() async throws {
        let rig = try await AIRig.make()
        rig.environment.settings.aiConfirmation = .confirmEach
        #expect(await eventually { rig.center.defaults.confirmation == .confirmEach })
        let approved = try await startForward(rig, confirmation: .followDefault, port: 15443)

        rig.environment.settings.aiConfirmation = .autoRun
        #expect(await eventually { rig.center.defaults.confirmation == .autoRun })
        #expect(rig.environment.sessions.forwards.state(of: approved).isRunning)

        let unasked = try await startForward(rig, confirmation: .followDefault, port: 15444)
        rig.environment.settings.aiConfirmation = .confirmEach

        #expect(await isTurnedOff(rig, unasked))
        #expect(rig.environment.sessions.forwards.state(of: approved).isRunning)
        await rig.stop()
    }

    @Test func aSuspendedAgentForwardStaysTracked() async throws {
        let rig = try await AIRig.make()
        rig.environment.settings.disconnectOnLock = true
        let id = try await startForward(rig, confirmation: .neverConfirm, port: 15445)
        let forwards = rig.environment.sessions.forwards
        let host = try #require(rig.environment.library.hosts.first)

        rig.environment.sessions.engine.handle(.screenLocked)
        #expect(await eventually { !forwards.state(of: id).isRunning })
        // A library change while the screen is locked.
        var renamed = HostEdit(host)
        renamed.label = "web-2"
        _ = try await rig.environment.hosts.update(host.id, renamed)
        await rig.environment.library.reload()
        try await Task.sleep(for: .milliseconds(100))
        rig.environment.sessions.engine.handle(.screenUnlocked)
        #expect(await eventually { forwards.state(of: id).isRunning })

        var hidden = renamed
        hidden.aiVisible = false
        _ = try await rig.environment.hosts.update(host.id, hidden)
        await rig.environment.library.reload()

        #expect(await isTurnedOff(rig, id))
        #expect(!forwards.state(of: id).isRunning)
        await rig.stop()
    }

    @Test func forwardApprovalDoesNotEnableAnEditedRule() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let id = try await AIAccessTests.forward(rig, host, port: 15432)
        let enabling = Task {
            try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])
        }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        let current = try await rig.environment.forwards.get(id)
        _ = try await rig.environment.forwards.update(id, ForwardEdit(
            name: current.name, hostID: current.hostID, kind: current.kind,
            rules: [ForwardRule(bindAddress: "0.0.0.0", listenPort: 15432, destinationHost: "db", destinationPort: 5432)]))

        rig.approvals.decide(card.id, .allowOnce)

        #expect(try await enabling.value.isError)
        #expect(try await rig.environment.forwards.get(id).enabled == false)
        #expect(rig.environment.sessions.forwards.state(of: id) == .inactive)
        await rig.stop()
    }

    @Test func forwardCardNamesListenAddressesBeyondLoopback() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let forward = try await rig.environment.forwards.create(NewForward(
            name: "db", hostID: host.id, kind: .local,
            rules: [ForwardRule(bindAddress: "0.0.0.0", listenPort: 15432, destinationHost: "db", destinationPort: 5432)]))
        let enabling = Task {
            try await rig.client.call("set_port_forward_enabled", ["forward_id": forward.id.uuidString, "enabled": true])
        }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        guard case .forward(let approval) = card.subject else {
            Issue.record("Expected a forward card")
            return
        }
        #expect(approval.exposedAddresses == ["0.0.0.0"])
        let text = AIPresentation.describe(card, localizer: Localizer(language: .english, preferredLanguages: ["en"]))
        #expect(text.effects.contains { $0.isWarning && $0.text.contains("0.0.0.0") })
        rig.approvals.decide(card.id, .reject)
        _ = try await enabling.value
        await rig.stop()
    }

    @Test func failedForwardStartIsReportedAndDisabled() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web")
        let id = try await AIAccessTests.forward(rig, host, port: 15432)
        rig.transport.busyPorts.set([15432])

        let result = try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])

        #expect(result.isError)
        #expect(try await rig.environment.forwards.get(id).enabled == false)
        await rig.stop()
    }

    @Test func hiddenJumpHostBlocksAgentForwards() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1", visible: false)
        let target = try await rig.host("internal", hostname: "10.0.0.2")
        try await rig.edit(target) { $0.jumpHostID = bastion.id }
        let id = try await AIAccessTests.forward(rig, target, port: 15432)

        let result = try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])

        #expect(result.isError)
        #expect(try await rig.environment.forwards.get(id).enabled == false)
        #expect(rig.transport.deliveries.get().isEmpty)
        await rig.stop()
    }

    @Test func agentStartedForwardStopsWhenItsRouteChanges() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1")
        let target = try await rig.host("internal", hostname: "10.0.0.2")
        try await rig.edit(target) { $0.jumpHostID = bastion.id }
        let id = try await AIAccessTests.forward(rig, target, port: 15432)
        let enabled = try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])
        try #require(!enabled.isError)
        try #require(await eventually {
            if case .active = rig.environment.sessions.forwards.state(of: id) { return true }
            return false
        })

        try await rig.edit(bastion) { $0.aiVisible = false }

        #expect(await eventually { rig.environment.sessions.forwards.state(of: id) == .inactive })
        #expect(await eventuallyAsync { (try? await rig.environment.forwards.get(id).enabled) == false })
        await rig.stop()
    }

    @Test func secretSplitAcrossStdoutWithStderrBetweenIsRedacted() async throws {
        let rig = try await AIRig.make()
        rig.transport.execHandler.set { _ in
            FakeExecStream(sequence: [(true, "pw=hun"), (false, "warning\n"), (true, "ter2\n")])
        }
        let host = try await rig.host("web")
        let session = try await rig.connect(host)

        let result = try await rig.run(session, "cat config")

        let output = result.string("output") ?? ""
        #expect(!output.contains("hun") || !output.contains("ter2"))
        #expect(output.contains("warning"))
        await rig.stop()
    }
}

@MainActor
@Suite("AI host deletion", .removesDefaultsSuites, .serialized)
struct AIHostDeletionTests {
    /// A bastion with a forward, and two visible hosts behind it, the first with a forward.
    struct Layout {
        let bastion: HostSnapshot
        let app: HostSnapshot
        let deep: HostSnapshot
        let tunnel: ForwardSnapshot
        let web: ForwardSnapshot
    }

    static func layout(_ rig: AIRig) async throws -> Layout {
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1")
        let app = try await rig.host("app", hostname: "10.0.0.2")
        let deep = try await rig.host("deep", hostname: "10.0.0.3")
        try await rig.edit(app) { $0.jumpHostID = bastion.id }
        try await rig.edit(deep) { $0.jumpHostID = app.id }
        let tunnel = try await rig.environment.forwards.create(NewForward(
            name: "db tunnel", hostID: bastion.id, kind: .local,
            rules: [ForwardRule(listenPort: 15432, destinationHost: "db", destinationPort: 5432)]))
        let web = try await rig.environment.forwards.create(NewForward(
            name: "web tunnel", hostID: app.id, kind: .local,
            rules: [ForwardRule(listenPort: 18080, destinationHost: "web", destinationPort: 80)]))
        return Layout(bastion: bastion, app: app, deep: deep, tunnel: tunnel, web: web)
    }

    static func deletion(_ card: AIPendingApproval) -> AIHostDeletionApproval? {
        guard case .deleteHost(let deletion) = card.subject else { return nil }
        return deletion
    }

    @Test func deletionWaitsForTheUserAndNamesWhatDependsOnTheHost() async throws {
        let rig = try await AIRig.make()
        let layout = try await Self.layout(rig)
        let deleting = Task { try await rig.client.call("delete_host", ["host_id": layout.bastion.id.uuidString]) }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        let deletion = try #require(Self.deletion(card))

        #expect(card.hostID == layout.bastion.id && !card.offersSessionDecision)
        #expect(deletion.dependentHosts.map(\.name) == ["app", "deep"])
        #expect(deletion.forwards.map(\.name) == ["db tunnel"])
        #expect(deletion.dependentForwards.map(\.name) == ["web tunnel"])
        #expect(try await rig.environment.hosts.get(layout.bastion.id).label == "bastion")
        let text = AIPresentation.describe(card, localizer: Localizer(language: .english, preferredLanguages: ["en"]))
        #expect(text.title.contains("bastion"))
        #expect(text.body.contains("app, deep") && text.body.contains("db tunnel") && text.body.contains("web tunnel"))
        #expect(text.effects.filter(\.isWarning).count == 2)

        rig.approvals.decide(card.id, .reject)
        #expect(try await deleting.value.isError)
        #expect(try await rig.environment.hosts.get(layout.bastion.id).label == "bastion")
        #expect(rig.center.activity.entries.contains { $0.action == .deleteHost && $0.result == .rejected })

        let again = Task { try await rig.client.call("delete_host", ["host_id": layout.bastion.id.uuidString]) }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        rig.approvals.decide(try #require(rig.approvals.pending.first).id, .allowOnce)
        #expect(try await !again.value.isError)
        let remaining = try await rig.environment.hosts.list(folderID: nil)
        #expect(!remaining.contains { $0.id == layout.bastion.id })
        #expect(remaining.first { $0.id == layout.app.id }?.jumpHostID == nil)
        #expect(try await rig.environment.forwards.list(folderID: nil).map(\.id) == [layout.web.id])
        await rig.stop()
    }

    @Test func deletionOfAHostWithoutDependentsStillAsks() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("lone")
        let deleting = Task { try await rig.client.call("delete_host", ["host_id": host.id.uuidString]) }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        let deletion = try #require(Self.deletion(card))
        #expect(deletion.dependentHosts.isEmpty && deletion.forwards.isEmpty && deletion.dependentForwards.isEmpty)
        #expect(deletion.address == "deploy@10.0.0.5")
        rig.approvals.decide(card.id, .allowOnce)
        #expect(try await !deleting.value.isError)
        #expect(try await rig.environment.hosts.list(folderID: nil).isEmpty)
        await rig.stop()
    }

    @Test func hiddenDependentRefusesTheDeletionWithoutACard() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1")
        let hidden = try await rig.host("secret-db", hostname: "10.0.0.3", visible: false)
        try await rig.edit(hidden) { $0.jumpHostID = bastion.id }

        let deletion = try await rig.client.call("delete_host", ["host_id": bastion.id.uuidString])

        #expect(deletion.isError)
        #expect(!deletion.text.contains("secret-db"))
        #expect(rig.approvals.pending.isEmpty)
        #expect(try await rig.environment.hosts.get(hidden.id).jumpHostID == bastion.id)
        await rig.stop()
    }

    @Test func approvalDoesNotDeleteAfterTheDependentsChanged() async throws {
        let rig = try await AIRig.make()
        let layout = try await Self.layout(rig)
        let deleting = Task { try await rig.client.call("delete_host", ["host_id": layout.bastion.id.uuidString]) }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        let late = try await rig.host("late", hostname: "10.0.0.9", visible: false)
        try await rig.edit(late) { $0.jumpHostID = layout.bastion.id }

        rig.approvals.decide(card.id, .allowOnce)

        #expect(try await deleting.value.isError)
        #expect(try await rig.environment.hosts.get(layout.bastion.id).label == "bastion")
        #expect(try await rig.environment.hosts.get(late.id).jumpHostID == layout.bastion.id)
        #expect(rig.center.activity.entries.contains { $0.action == .deleteHost && $0.result == .stale })
        await rig.stop()
    }
}

@MainActor
@Suite("AI watch terminals", .removesDefaultsSuites, .serialized)
struct AIWatchRetentionTests {
    static func drop(_ rig: AIRig, _ hostname: String) {
        for connection in rig.transport.connections.get() where connection.endpoint.host == hostname { connection.drop() }
    }

    @Test func endedSessionIsReleasedWhenTheUserClosesItsTab() async throws {
        let rig = try await AIRig.make()
        let ending = try await rig.host("ending", hostname: "10.0.0.1")
        let live = try await rig.host("live", hostname: "10.0.0.2")
        let ended = try await rig.connect(ending)
        let running = try await rig.connect(live)
        let window = UUID()
        rig.center.sessions.showTab(ended, in: window)
        rig.center.sessions.showTab(running, in: window)

        Self.drop(rig, "10.0.0.1")
        #expect(await eventually { rig.center.sessions.session(ended)?.hasEnded == true })
        #expect(rig.center.sessions.session(ended) != nil)

        rig.center.sessions.hideTab(running)
        rig.center.sessions.hideTab(ended)

        #expect(rig.center.sessions.session(ended) == nil)
        #expect(rig.center.sessions.session(running)?.windowID == nil)
        #expect(rig.center.sessions.session(running)?.hasEnded == false)
        await rig.stop()
    }

    @Test func endedSessionsKeepAtMostTheLimit() async throws {
        let rig = try await AIRig.make()
        rig.center.sessions.endedLimit = 2
        var ids: [UUID] = []
        for index in 1...3 {
            let host = try await rig.host("host\(index)", hostname: "10.0.0.\(index)")
            ids.append(try await rig.connect(host))
        }
        let live = try await rig.connect(try await rig.host("live", hostname: "10.0.0.9"))

        for index in 1...3 {
            Self.drop(rig, "10.0.0.\(index)")
            #expect(await eventually { rig.center.sessions.session(ids[index - 1])?.hasEnded != false })
        }

        #expect(rig.center.sessions.sessions.map(\.id) == [ids[1], ids[2], live])
        await rig.stop()
    }
}

@MainActor
@Suite("AI quit", .removesDefaultsSuites, .serialized)
struct AIQuitTests {
    @Test func agentOnlyWorkAsksBeforeQuit() async throws {
        let rig = try await AIRig.make()
        let held = FakeExecStream(hold: true)
        defer { held.release() }
        rig.transport.execHandler.set { _ in held }
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        #expect(!QuitCoordinator.hasLiveWork(rig.environment))

        let running = Task { try await rig.run(session, "sleep 600") }
        #expect(await eventually { rig.center.sessions.session(session)?.isRunning == true })

        #expect(!rig.environment.sessions.hasLiveWork)
        #expect(QuitCoordinator.hasLiveWork(rig.environment))
        held.release()
        _ = try await running.value
        await rig.stop()
    }
}

/// Polls an async condition until it holds or two seconds pass.
@MainActor
func eventuallyAsync(_ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
