import Darwin
import Foundation
import TermosAI
import TermosSession
import TermosSSH
import TermosStore
import TermosTerminal
import Synchronization
import Testing

@testable import TermosApp

/// The app with AI access on, a fake SSH transport and an MCP client.
@MainActor
struct AIRig {
    let environment: AppEnvironment
    let transport: FakeAITransport
    let client: AIMCPClient
    let secrets: BreakableSecretStore
    let authenticator: FakeAuthenticator
    let pasteboard: FakePasteboard

    var center: AIAccessCenter { environment.aiAccess }
    var approvals: AIApprovalCenter { center.approvals }

    static func make(notifier: SilentTransferNotifier = SilentTransferNotifier()) async throws -> AIRig {
        let transport = FakeAITransport()
        let secrets = BreakableSecretStore()
        let authenticator = FakeAuthenticator()
        let pasteboard = FakePasteboard()
        let environment = try AppEnvironment.inMemory(
            defaults: makeDefaults(), secretStore: secrets, authenticator: authenticator, pasteboard: pasteboard,
            sleeper: GateSleeper(), transport: transport, notifier: notifier)
        await environment.start()
        let port = try freeLoopbackPort()
        await environment.aiAccess.configurationChanged(enabled: true, port: port)
        guard case .running(let bound) = environment.aiAccess.serverState else {
            throw AIMCPClient.Failure.malformed("server state \(environment.aiAccess.serverState)")
        }
        let client = AIMCPClient(port: bound, token: try environment.aiAccess.currentToken())
        _ = try await client.initialize()
        return AIRig(
            environment: environment, transport: transport, client: client, secrets: secrets,
            authenticator: authenticator, pasteboard: pasteboard)
    }

    /// A visible host with a saved password whose key the user already trusts.
    @discardableResult
    func host(
        _ label: String, hostname: String = "10.0.0.5", password: String = "hunter2",
        confirmation: HostCommandConfirmation = .neverConfirm, visible: Bool = true, trusted: Bool = true
    ) async throws -> HostSnapshot {
        let created = try await addHost(
            environment, label: label, hostname: hostname, username: "deploy", authMethod: .password, password: password)
        var edit = HostEdit(created)
        edit.aiVisible = visible
        edit.aiConfirmation = confirmation
        let host = try await environment.hosts.update(created.id, edit)
        await environment.library.reload()
        if trusted { transport.trust(hostname) }
        return host
    }

    func edit(_ host: HostSnapshot, _ change: (inout HostEdit) -> Void) async throws {
        let current = try await environment.hosts.get(host.id)
        var edit = HostEdit(current)
        change(&edit)
        _ = try await environment.hosts.update(host.id, edit)
        await environment.library.reload()
    }

    func connect(_ host: HostSnapshot) async throws -> UUID {
        let result = try await client.call("ssh_connect", ["host_id": host.id.uuidString])
        guard let id = result.string("session_id").flatMap(UUID.init(uuidString:)) else {
            throw AIMCPClient.Failure.malformed(result.text)
        }
        return id
    }

    func run(_ session: UUID, _ command: String, approval: String? = nil) async throws -> AIMCPClient.ToolResult {
        var arguments: [String: Any] = ["session_id": session.uuidString, "command": command]
        if let approval { arguments["approval_id"] = approval }
        return try await client.call("ssh_run", arguments)
    }

    /// Runs a command on a host that asks first, answering the card with `decision`.
    func run(_ session: UUID, _ command: String, deciding decision: AIApprovalDecision) async throws -> AIMCPClient.ToolResult {
        let first = try await run(session, command)
        guard first.string("status") == "awaiting_user_approval", let approval = first.string("approval_id") else { return first }
        guard await eventually({ approvals.pending.contains { $0.id.uuidString == approval } }),
              let id = UUID(uuidString: approval) else {
            throw AIMCPClient.Failure.malformed("no card for \(approval)")
        }
        approvals.decide(id, decision)
        return try await run(session, command, approval: approval)
    }

    func stop() async {
        await center.shutdown()
        await environment.sessions.shutdown(deadline: .seconds(1))
    }
}

/// An in-memory secret store that can be made to fail, as a locked Keychain does.
final class BreakableSecretStore: SecretStore, @unchecked Sendable {
    private let inner = InMemorySecretStore()
    let broken = Locked(false)

    func save(_ secret: String, ref: UUID) throws -> UUID {
        if broken.get() { throw StoreError.secretStoreUnavailable }
        return try inner.save(secret, ref: ref)
    }

    func load(_ ref: UUID) throws -> String? {
        if broken.get() { throw StoreError.secretStoreUnavailable }
        return try inner.load(ref)
    }

    func delete(_ ref: UUID) throws { try inner.delete(ref) }
    func listReferences() throws -> Set<UUID> { try inner.listReferences() }
    func creationDate(of ref: UUID) throws -> Date? { try inner.creationDate(of: ref) }
}

private let nextLoopbackPort = Mutex(Int.random(in: 20_000..<40_000))

/// A free port that no other caller in this process gets. It lies below the ephemeral range:
/// a port the system picks can be taken by an outgoing connection before the server listens.
func freeLoopbackPort() throws -> Int {
    for _ in 0..<200 {
        let port = nextLoopbackPort.withLock { next in
            defer { next += 1 }
            return next
        }
        if try canBindLoopback(port) { return port }
    }
    throw POSIXError(.EADDRINUSE)
}

private func canBindLoopback(_ port: Int) throws -> Bool {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    address.sin_port = in_port_t(port).bigEndian
    return withUnsafePointer(to: address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}

/// Listens on a loopback port until closed, as another app holding the port would.
final class PortHolder {
    let port: Int
    private let descriptor: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                guard bind(descriptor, pointer, length) == 0, listen(descriptor, 1) == 0 else { return -1 }
                return getsockname(descriptor, pointer, &length)
            }
        }
        guard result == 0 else {
            Darwin.close(descriptor)
            throw POSIXError(.EADDRINUSE)
        }
        self.descriptor = descriptor
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { Darwin.close(descriptor) }
}

@MainActor
@Suite("AI access", .removesDefaultsSuites, .serialized)
struct AIAccessTests {
    @Test func serverRunsOnlyWhileEnabledAndAsksForTheToken() async throws {
        let rig = try await AIRig.make()
        let names = try await rig.client.toolNames()
        #expect(names.contains("ssh_run") && names.contains("list_hosts") && names.contains("set_port_forward_enabled"))
        let wrong = AIMCPClient(port: rig.client.port, token: "wrong-token")
        let (status, _) = try await wrong.post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        #expect(status == 401)
        await rig.center.configurationChanged(enabled: false, port: rig.client.port)
        #expect(rig.center.serverState == .stopped)
        await #expect(throws: (any Error).self) { _ = try await rig.client.toolNames() }
        await rig.stop()
    }

    @Test func rotatingTheTokenLocksOutTheOldOne() async throws {
        let rig = try await AIRig.make()
        let fresh = try await rig.center.rotateToken()
        #expect(fresh != rig.client.token)
        guard case .running(let port) = rig.center.serverState else {
            Issue.record("Server stopped after rotation")
            return
        }
        let (status, _) = try await AIMCPClient(port: port, token: rig.client.token).post(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        #expect(status == 401)
        #expect(try await AIMCPClient(port: port, token: fresh).toolNames().contains("ssh_connect"))
        await rig.stop()
    }

    @Test func aTakenPortIsReportedInWords() async throws {
        let environment = try await makeEnvironment()
        let holder = try PortHolder()
        defer { holder.close() }
        await environment.aiAccess.configurationChanged(enabled: true, port: holder.port)
        #expect(environment.aiAccess.serverState == .failed(.portInUse(holder.port)))
        let text = AIPresentation.serverText(environment.aiAccess.serverState, enabled: true, port: holder.port, localizer: environment.settings.localizer)
        #expect(text.contains(String(holder.port)) && text.contains("another app"), "\(text)")
        await environment.aiAccess.shutdown()
    }

    @Test func foreignHostAndOriginHeadersAreRefused() async throws {
        let rig = try await AIRig.make()
        let body = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
        let common = "Authorization: Bearer \(rig.client.token)\r\nAccept: application/json\r\nContent-Type: application/json\r\n"
        let port = rig.client.port
        let good = try rawHTTPStatus(port: port, head: "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n" + common, body: body)
        #expect(good == 200)
        let foreignHost = try rawHTTPStatus(port: port, head: "POST /mcp HTTP/1.1\r\nHost: attacker.example:\(port)\r\n" + common, body: body)
        #expect(foreignHost == 403 || foreignHost == 421 || foreignHost == 400)
        let foreignOrigin = try rawHTTPStatus(
            port: port, head: "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://attacker.example\r\n" + common, body: body)
        #expect(foreignOrigin == 403)
        await rig.stop()
    }

    @Test func hiddenHostsDoNotExistForAgents() async throws {
        let rig = try await AIRig.make()
        let shown = try await rig.host("web")
        let hidden = try await rig.host("db", hostname: "10.0.0.6", visible: false)
        let list = try await rig.client.call("list_hosts")
        #expect(list.text.contains(shown.id.uuidString))
        #expect(!list.text.contains(hidden.id.uuidString))
        let connect = try await rig.client.call("ssh_connect", ["host_id": hidden.id.uuidString])
        #expect(connect.isError)
        #expect(rig.transport.deliveries.get().isEmpty)
        let get = try await rig.client.call("get_host", ["host_id": hidden.id.uuidString])
        #expect(get.isError)
        await rig.stop()
    }

    @Test func agentCannotRewriteRoutesOfHiddenDependents() async throws {
        let rig = try await AIRig.make()
        let bastion = try await rig.host("bastion", hostname: "10.0.0.1")
        let jump = try await rig.host("jump", hostname: "10.0.0.2")
        let hidden = try await rig.host("hidden", hostname: "10.0.0.3", visible: false)
        try await rig.edit(jump) { $0.jumpHostID = bastion.id }
        try await rig.edit(hidden) { $0.jumpHostID = jump.id }

        let update = try await rig.client.call("update_host", ["host_id": bastion.id.uuidString, "hostname": "10.0.0.6"])
        let deletion = try await rig.client.call("delete_host", ["host_id": jump.id.uuidString])

        #expect(update.isError)
        #expect(deletion.isError)
        #expect(try await rig.environment.hosts.get(bastion.id).hostname == bastion.hostname)
        #expect(try await rig.environment.hosts.get(hidden.id).jumpHostID == jump.id)
        await rig.stop()
    }

    @Test func approvalCardsAllowOnceRejectAndAllowForTheSession() async throws {
        let rig = try await AIRig.make()
        rig.transport.execHandler.set { _ in FakeExecStream(stdout: ["ran\n"]) }
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let scripts = { rig.transport.connections.get().flatMap { $0.streams.get().map(\.stream.input) } }
        let session = try await rig.connect(host)

        let first = try await rig.run(session, "uptime")
        #expect(first.string("status") == "awaiting_user_approval")
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        #expect(card.subject == .operation(AIOperation(hostID: host.id, sessionID: session, kind: .command("uptime"))))
        #expect(card.hostID == host.id && card.offersSessionDecision)
        #expect(rig.transport.connections.get().flatMap { $0.streams.get() }.isEmpty)
        rig.approvals.decide(card.id, .allowOnce)
        let allowed = try await rig.run(session, "uptime", approval: card.id.uuidString)
        #expect(!allowed.isError)
        #expect(allowed.string("output")?.contains("ran") == true)
        #expect(scripts().last?.contains(" -c 'uptime' </dev/null") == true)

        let rejected = try await rig.run(session, "rm -rf /srv/app", deciding: .reject)
        #expect(rejected.isError)
        #expect(!scripts().contains { $0.contains("rm -rf") })

        let granted = try await rig.run(session, "ls", deciding: .allowSession)
        #expect(!granted.isError)
        let next = try await rig.run(session, "whoami")
        #expect(next.string("output")?.contains("ran") == true)
        #expect(scripts().last?.contains(" -c 'whoami' </dev/null") == true)

        #expect(await eventually { rig.center.activity.entries.contains { $0.detail.contains("rm -rf") && $0.result == .rejected } })
        let entries = rig.center.activity.entries
        #expect(entries.contains { $0.action == .command && $0.detail == "uptime" && $0.result == .succeeded })
        #expect(entries.contains { $0.action == .connect && $0.hostID == host.id })
        await rig.stop()
    }

    @Test func approvalsNotifyOnlyWhileTheAppIsInactive() async throws {
        let notifier = SilentTransferNotifier()
        let rig = try await AIRig.make(notifier: notifier)
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let session = try await rig.connect(host)
        _ = try await rig.run(session, "uptime")
        #expect(await eventually { rig.approvals.pending.count == 1 })
        #expect(notifier.posted.isEmpty)
        notifier.appIsActive = false
        _ = try await rig.run(session, "df -h")
        #expect(await eventually { rig.approvals.pending.count == 2 })
        #expect(notifier.posted.count == 1)
        #expect(notifier.posted.first?.body.hasPrefix("web:") == true)
        await rig.stop()
    }

    @Test func aSessionDecisionIsIgnoredWhereItIsNotOffered() async throws {
        let center = AIApprovalCenter(sleeper: GateSleeper())
        let approval = AIForwardApproval(forwardID: UUID(), name: "db", direction: .localToRemote, rules: [])
        let decision = Task { await center.approveForward(approval, hostID: UUID(), hostLabel: "web") }
        #expect(await eventually { center.pending.count == 1 })
        let card = try #require(center.pending.first)
        #expect(!card.offersSessionDecision)
        center.decide(card.id, .allowSession)
        #expect(center.pending.count == 1)
        center.decide(UUID(), .allowOnce)
        #expect(center.pending.count == 1)
        center.decide(card.id, .allowOnce)
        #expect(await decision.value)
        #expect(center.pending.isEmpty)
    }

    @Test func aForwardCardRejectsItselfWhenItExpires() async throws {
        let sleeper = GateSleeper()
        let center = AIApprovalCenter(sleeper: sleeper, forwardTimeout: 30)
        let approval = AIForwardApproval(forwardID: UUID(), name: "db", direction: .remoteToLocal, rules: [])
        let decision = Task { await center.approveForward(approval, hostID: UUID(), hostLabel: "web") }
        #expect(await eventually { center.pending.count == 1 })
        #expect(await settle { await sleeper.pending == 1 })
        await sleeper.releaseAll()
        #expect(await decision.value == false)
        #expect(center.pending.isEmpty)
    }

    @Test func hidingAHostEndsItsSessionsAndCards() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let session = try await rig.connect(host)
        _ = try await rig.run(session, "uptime")
        #expect(await eventually { rig.approvals.pending.count == 1 })
        try await rig.edit(host) { $0.aiVisible = false }
        #expect(await eventually { rig.center.sessions.sessions.isEmpty && rig.approvals.pending.isEmpty })
        let after = try await rig.run(session, "uptime")
        #expect(after.isError)
        await rig.stop()
    }

    @Test func anAgentTerminalFollowsTheAppearanceLikeATab() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web")
        _ = try await rig.connect(host)
        let watch = try #require(rig.center.sessions.sessions.first)
        rig.environment.sessions.isDark = false
        #expect(watch.terminal.appearance.palette == TerminalStyle.day)
        rig.environment.sessions.isDark = true
        #expect(watch.terminal.appearance.palette == TerminalStyle.night)
        rig.environment.settings.defaultPalette = .day
        #expect(await eventually { watch.terminal.appearance.palette == TerminalStyle.day })
        rig.environment.settings.fontSize = 17
        #expect(await eventually { watch.terminal.appearance.fontSize == 17 })
        #expect(watch.terminal.policy == AIAccessCenter.watchPolicy)
        // Notices are colored, not faint: SGR 2 would fade them toward the background.
        let notice = String(decoding: AITerminalLines.noticeLine("\u{2191} /tmp/a"), as: UTF8.self)
        #expect(!notice.contains("\u{1B}[2m"))
        await rig.stop()
    }

    @Test func aPolicyChangeMakesAnOldApprovalStale() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let session = try await rig.connect(host)
        let first = try await rig.run(session, "uptime")
        let approval = try #require(first.string("approval_id"))
        #expect(await eventually { rig.approvals.pending.count == 1 })
        try await rig.edit(host) { $0.aiConfirmation = .neverConfirm }
        #expect(await eventually { rig.approvals.pending.isEmpty })
        let late = try await rig.run(session, "uptime", approval: approval)
        #expect(late.isError)
        await rig.stop()
    }

    @Test func takeOverStopsTheCommandOnTheServerAndShowsAnUnconfirmedStop() async throws {
        let rig = try await AIRig.make()
        rig.transport.execHandler.set { _ in FakeExecStream(hold: true) }
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        let watch = try #require(rig.center.sessions.session(session))
        let connection = try #require(rig.transport.connections.get().last)
        connection.scriptStatus.set(1)
        let running = Task { try await rig.run(session, "sleep 600") }
        // The session counts a command as running before it reaches the server.
        try #require(await eventually { connection.streams.get().contains { $0.stream.input.contains("sleep 600") } })

        rig.center.sessions.takeOver(session)

        let result = try await running.value
        #expect(result.isError)
        #expect(connection.scripts.get().count == 1)
        #expect(connection.scripts.get().first?.contains("kill -TERM $t") == true)
        #expect(watch.transcript.last?.outcome == .stopUnconfirmed)
        #expect(rig.center.activity.entries.contains { $0.action == .command && $0.result == .stopUnconfirmed })
        await rig.stop()
    }

    @Test func watchTabsOpenInTheWindowAndTakeOverPausesTheAgent() async throws {
        let rig = try await AIRig.make()
        rig.transport.execHandler.set { _ in FakeExecStream(stdout: ["ok\n"]) }
        let window = WindowModel(environment: rig.environment)
        rig.environment.sessions.registerWindow(window.id)
        let host = try await rig.host("web")
        let session = try await rig.connect(host)
        let watch = try #require(rig.center.sessions.session(session))
        #expect(watch.windowID == window.id)
        #expect(window.watchTabs.map(\.id) == [session])
        #expect(window.activeSession == nil)
        _ = try await rig.run(session, "date")
        #expect(watch.transcript.map(\.text) == ["date"])

        window.takeOver(session)
        #expect(watch.isTakenOver)
        #expect(window.tabs.count == 1 && window.tabs.first?.hostID == host.id)
        let refused = try await rig.run(session, "date")
        #expect(refused.isError)
        window.handBack(session)
        #expect(try await rig.run(session, "date").isError == false)

        rig.environment.settings.aiCloseBehavior = .keepAlive
        window.requestClose(session)
        #expect(watch.windowID == nil && rig.center.sessions.session(session) != nil)
        window.show(session)
        #expect(watch.windowID == window.id && window.activeWatch === watch)
        rig.environment.settings.aiCloseBehavior = .disconnect
        window.requestClose(session)
        #expect(rig.center.sessions.session(session) == nil)
        await rig.stop()
    }

    @Test func takeoverCancelsRunningWorkAndRevokesSessionGrant() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let session = try await rig.connect(host)
        let held = FakeExecStream(hold: true)
        defer { held.release() }
        rig.transport.execHandler.set { _ in held }
        let first = try await rig.run(session, "true")
        let approval = try #require(first.string("approval_id"))
        try #require(await eventually { rig.approvals.pending.count == 1 })
        rig.approvals.decide(try #require(UUID(uuidString: approval)), .allowSession)
        let execution = Task { try await rig.run(session, "true", approval: approval) }
        try #require(await eventually { rig.transport.connections.get().contains { !$0.streams.get().isEmpty } })

        rig.center.sessions.takeOver(session)
        #expect(await eventually { held.cancelled.get() })
        rig.center.sessions.handBack(session)

        let next = try await rig.run(session, "pwd")
        #expect(next.string("status") == "awaiting_user_approval")
        held.release()
        #expect(try await execution.value.isError)
        await rig.stop()
    }

    @Test func hostsThatHideTabsRunWithoutOne() async throws {
        let rig = try await AIRig.make()
        let window = WindowModel(environment: rig.environment)
        rig.environment.sessions.registerWindow(window.id)
        let host = try await rig.host("web")
        try await rig.edit(host) { $0.aiTab = .off }
        let session = try await rig.connect(host)
        #expect(rig.center.sessions.session(session)?.windowID == nil)
        #expect(window.watchTabs.isEmpty)
        await rig.stop()
    }

    @Test func theDefaultTabSettingDecidesTheNextConnection() async throws {
        let rig = try await AIRig.make()
        let window = WindowModel(environment: rig.environment)
        rig.environment.sessions.registerWindow(window.id)
        let host = try await rig.host("web")
        #expect(host.aiTab == .followDefault)

        // The center reads the setting when its observation fires, on a later main actor turn.
        rig.environment.settings.aiShowsTabs = false
        _ = await settle { false }
        let hidden = try await rig.connect(host)
        #expect(rig.center.sessions.session(hidden)?.windowID == nil)
        #expect(window.watchTabs.isEmpty)

        rig.environment.settings.aiShowsTabs = true
        _ = await settle { false }
        let shown = try await rig.connect(host)
        #expect(rig.center.sessions.session(shown)?.windowID == window.id)
        #expect(window.watchTabs.map(\.id) == [shown])
        await rig.stop()
    }

    @Test func tokenIsShownAndCopiedOnlyAfterTheOwnerConfirms() async throws {
        let rig = try await AIRig.make()
        let model = AIAccessModel(environment: rig.environment)
        let token = rig.client.token
        #expect(!model.snippet(for: .claudeCode).contains(token))
        #expect(model.snippet(for: .claudeCode).contains(AIAccessModel.concealed))
        rig.authenticator.fail(with: .failed)
        let reveal = Task { await model.toggleToken(reason: "test") }
        await reveal.value
        #expect(model.token == .failed(.authenticationFailed))
        #expect(rig.pasteboard.contents == nil)
        rig.authenticator.fail(with: nil)
        await model.copySnippet(.codex, reason: "test")
        let copied = try #require(rig.pasteboard.contents)
        #expect(copied.contains("Bearer \(token)") && copied.contains(rig.center.endpoint))
        #expect(model.revealedToken == nil)
        let shown = Task { await model.toggleToken(reason: "test") }
        #expect(await eventually { model.revealedToken == token })
        #expect(rig.authenticator.requests == 3)
        model.hideToken()
        shown.cancel()
        await rig.stop()
    }

    @Test func clientSnippetsParse() throws {
        let endpoint = "http://127.0.0.1:51837/mcp"
        for client in [AIClientKind.cursor, .vsCode, .generic] {
            let data = Data(client.snippet(endpoint: endpoint, token: "abc").utf8)
            #expect((try? JSONSerialization.jsonObject(with: data)) is [String: Any], "\(client)")
        }
        #expect(AIClientKind.claudeCode.snippet(endpoint: endpoint, token: "abc").hasPrefix("claude mcp add --transport http termos "))
        #expect(AIClientKind.codex.snippet(endpoint: endpoint, token: "abc").contains("[mcp_servers.termos]"))
    }

    @Test func hiddenCharactersAreShownOnTheCard() {
        let command = "echo safe\u{202E}gnp.exe\u{200B}"
        #expect(TerminalTextVisibility.hasHiddenCharacters(command))
        let shown = TerminalTextVisibility.visible(command)
        #expect(shown == "echo safe\u{27E8}U+202E\u{27E9}gnp.exe\u{27E8}U+200B\u{27E9}")
        #expect(TerminalTextVisibility.visible("ls -la\n\tpwd") == "ls -la\n\tpwd")
    }

    @Test func sudoIsRecognizedOnlyWhereItRunsAsACommand() {
        #expect(AIOperation.mentionsSudo("sudo systemctl restart nginx"))
        #expect(AIOperation.mentionsSudo("cd /srv && sudo -n true"))
        #expect(!AIOperation.mentionsSudo("cat /etc/sudoers.d/x"))
        #expect(!AIOperation.mentionsSudo("ls /usr/bin/sudo"))
        #expect(!AIOperation.mentionsSudo("pseudo"))
        #expect(AIOperation.mentionsSudo("ls; sudo id"))
        #expect(AIOperation.mentionsSudo("echo x | sudo tee /etc/motd"))
        #expect(AIOperation.mentionsSudo("(sudo id)"))
        #expect(AIOperation.mentionsSudo("  sudo\n"))
        #expect(!AIOperation.mentionsSudo("echo sudo"))
        #expect(!AIOperation.mentionsSudo("grep sudo /var/log/auth.log"))
    }

    @Test func autoRunHostGivesTheSavedPasswordToSudoWithoutACard() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        let session = try await rig.connect(host)
        let result = try await rig.run(session, "sudo true")
        #expect(result.string("status") == nil, "\(result.text)")
        #expect(result.isError == false, "\(result.text)")
        #expect(rig.approvals.pending.isEmpty)
        let input = rig.transport.connections.get().flatMap { $0.streams.get() }.map(\.stream.input)
        #expect(input.contains { $0.contains("sudo -S -p ''") })
        await rig.stop()
    }

    @Test func autoRunChosenInTheHostEditorRunsCommandsWithoutACard() async throws {
        let rig = try await AIRig.make()
        rig.environment.settings.aiConfirmation = .confirmEach
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let editor = HostEditorModel(editing: host, environment: rig.environment)
        editor.aiConfirmation = .neverConfirm
        #expect(await editor.save() != nil)
        let session = try await rig.connect(host)
        for command in ["uptime", "sudo systemctl restart nginx"] {
            let result = try await rig.run(session, command)
            #expect(result.string("status") == nil, "\(command): \(result.text)")
        }
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/tmp/a.txt", "content": "x",
        ])
        #expect(uploaded.string("status") == nil, "\(uploaded.text)")
        #expect(rig.approvals.pending.isEmpty)
        await rig.stop()
    }

    @Test func uploadReplacesAFileWithoutPosixRename() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        rig.transport.sftp.offersPosixRename = false
        rig.transport.sftp.setFile("/home/tester/run.sh", Data("old".utf8), mode: 0o750)
        let session = try await rig.connect(host)
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/home/tester/run.sh", "content": "new",
        ])
        #expect(uploaded.string("status") == nil && !uploaded.isError, "\(uploaded.text)")
        #expect(rig.transport.sftp.data("/home/tester/run.sh") == Data("new".utf8))
        #expect(rig.transport.sftp.node("/home/tester/run.sh")?.mode == 0o750)
        #expect(rig.transport.sftp.children(of: "/home/tester") == ["run.sh"])
        await rig.stop()
    }

    @Test func anInterruptedReplacementNamesTheBackupToTheAgentAndTheUser() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        rig.transport.sftp.offersPosixRename = false
        rig.transport.sftp.setFile("/home/tester/run.sh", Data("old".utf8))
        rig.transport.sftp.refusesRenamesTo = "/home/tester/run.sh"
        let session = try await rig.connect(host)
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/home/tester/run.sh", "content": "new",
        ])
        let left = rig.transport.sftp.children(of: "/home/tester")
        let backup = try #require(left.first)
        #expect(left.count == 1 && backup.hasSuffix(".sftp-part"), "\(left)")
        #expect(rig.transport.sftp.data("/home/tester/" + backup) == Data("old".utf8))
        #expect(uploaded.isError && uploaded.text.contains("/home/tester/" + backup), "\(uploaded.text)")
        let watch = try #require(rig.center.sessions.session(session))
        #expect(watch.transcript.last?.outcome == .recoveryRequired(backupName: backup))
        #expect(await eventually {
            rig.center.activity.entries.contains {
                $0.action == .upload && $0.result == .recoveryRequired(backupName: backup)
                    && $0.detail == "/home/tester/run.sh (\(backup))"
            }
        }, "\(rig.center.activity.entries.map(\.detail))")
        for language in [AppLanguage.english, .russian] {
            let shown = AIPresentation.result(
                .recoveryRequired(backupName: backup), localizer: Localizer(language: language))
            #expect(shown.isFailure && shown.text.contains(backup), "\(shown.text)")
        }
        await rig.stop()
    }

    @Test func downloadsFollowLinksAndRefuseDirectoriesAndOversizedContent() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        let content = String(repeating: "line of a log\n", count: 8000)
        rig.transport.sftp.setFile("/home/tester/app.log", Data(content.utf8))
        rig.transport.sftp.setSymlink("/home/tester/latest.log", to: "app.log")
        rig.transport.sftp.setFile("/home/tester/huge.bin", Data(repeating: 1, count: 9_000_000))
        let session = try await rig.connect(host)
        func download(_ path: String) async throws -> AIMCPClient.ToolResult {
            try await rig.client.call("ssh_download", ["session_id": session.uuidString, "remote_path": path])
        }
        let linked = try await download("/home/tester/latest.log")
        #expect(linked.string("content") == content, "\(linked.text.prefix(200))")
        let directory = try await download("/home/tester")
        #expect(directory.text == "The remote host refused the operation." && directory.isError, "\(directory.text)")
        let huge = try await download("/home/tester/huge.bin")
        #expect(huge.isError && huge.text == "The size limit was exceeded.", "\(huge.text)")
        await rig.stop()
    }

    @Test func autoRunHostTransfersLocalFilesWithoutACardAndLogsBothPaths() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .neverConfirm)
        let session = try await rig.connect(host)
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("up.txt")
        try Data("from the mac".utf8).write(to: source)
        let destination = directory.appendingPathComponent("down.txt")
        rig.transport.sftp.setFile("/home/tester/remote.txt", Data("from the host".utf8))
        let uploaded = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/home/tester/up.txt", "local_path": source.path,
        ])
        #expect(uploaded.string("status") == nil && !uploaded.isError, "\(uploaded.text)")
        let downloaded = try await rig.client.call("ssh_download", [
            "session_id": session.uuidString, "remote_path": "/home/tester/remote.txt", "local_path": destination.path,
        ])
        #expect(downloaded.string("status") == nil && !downloaded.isError, "\(downloaded.text)")
        #expect(rig.approvals.pending.isEmpty)
        #expect(rig.transport.sftp.data("/home/tester/up.txt") == Data("from the mac".utf8))
        #expect(try Data(contentsOf: destination) == Data("from the host".utf8))
        // The log keeps the /private prefix of a resolved path, which Foundation drops.
        let resolved = { (url: URL) -> String in
            guard let path = realpath(url.path, nil) else { return url.path }
            defer { free(path) }
            return String(cString: path)
        }
        let entries = rig.center.activity.entries
        #expect(await eventually {
            rig.center.activity.entries.contains {
                $0.action == .upload && $0.result == .succeeded
                    && $0.detail == "\(resolved(source)) -> /home/tester/up.txt"
            }
        })
        #expect(await eventually {
            rig.center.activity.entries.contains {
                $0.action == .download && $0.result == .succeeded
                    && $0.detail == "/home/tester/remote.txt -> \(resolved(destination.deletingLastPathComponent()))/down.txt"
            }
        }, "\(entries.map(\.detail))")
        await rig.stop()
    }

    @Test func hostsThatAskStillAskBeforeLocalFileTransfers() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let session = try await rig.connect(host)
        let directory = try workspaceTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("up.txt")
        try Data("x".utf8).write(to: source)
        let first = try await rig.client.call("ssh_upload", [
            "session_id": session.uuidString, "remote_path": "/home/tester/up.txt", "local_path": source.path,
        ])
        #expect(first.string("approval_id") != nil, "\(first.text)")
        #expect(rig.transport.sftp.data("/home/tester/up.txt") == nil)
        await rig.stop()
    }

    @Test func savedSudoPasswordRequiresAnExactApprovalOnHostsThatAsk() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let session = try await rig.connect(host)
        let granted = try await rig.run(session, "true", deciding: .allowSession)
        #expect(granted.isError == false, "\(granted.text)")
        let first = try await rig.run(session, "sudo true")
        let id = try #require(first.string("approval_id").flatMap(UUID.init(uuidString:)))
        try #require(await eventually { rig.approvals.card(id) != nil })
        let card = try #require(rig.approvals.card(id))
        #expect(!card.offersSessionDecision)
        rig.approvals.decide(id, .allowOnce)
        #expect(try await rig.run(session, "sudo false", approval: id.uuidString).isError)
        #expect(try await rig.run(session, "sudo true", approval: id.uuidString).isError == false)
        #expect(try await rig.run(session, "sudo true").string("approval_id") != id.uuidString)
        await rig.stop()
    }

    @Test func streamRedactionSurvivesChunkBoundaries() {
        var redactor = AIStreamRedactor(secrets: ["hunter2"])
        var output = redactor.feed(Data("pass: hun".utf8))
        output.append(redactor.feed(Data("ter2 done".utf8)))
        output.append(redactor.finish())
        let text = String(decoding: output, as: UTF8.self)
        #expect(!text.contains("hunter2"))
        #expect(text.contains("done"))
    }

    @Test func storeDirectoryCreatesHiddenHostsWithoutCredentials() async throws {
        let rig = try await AIRig.make()
        let created = try await rig.client.call("create_host", ["label": "new", "hostname": "10.9.9.9", "username": "ops"])
        #expect(!created.isError)
        let stored = try #require(try await rig.environment.hosts.list(folderID: nil).first { $0.label == "new" })
        #expect(!stored.aiVisible && stored.authMethod == .ask && !stored.hasPassword && stored.username == "ops")
        await rig.stop()
    }

    @Test func agentsSetOnlyAMethodWithoutASecret() async throws {
        let rig = try await AIRig.make()
        let created = try await rig.client.call("create_host", ["hostname": "10.9.9.8", "auth_method": "agent"])
        #expect(!created.isError)
        let stored = try #require(try await rig.environment.hosts.list(folderID: nil).first { $0.hostname == "10.9.9.8" })
        #expect(stored.authMethod == .agent)

        let host = try await rig.host("db")
        let refused = try await rig.client.call("update_host", ["host_id": host.id.uuidString, "auth_method": "ask"])
        #expect(refused.isError)
        let kept = try await rig.environment.hosts.get(host.id)
        #expect(kept.authMethod == .password && kept.hasPassword)
        #expect(try await rig.environment.hosts.password(for: host.id) == "hunter2")
        await rig.stop()
    }

    @Test func forwardsAskFirstOnConfirmingHosts() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("web", confirmation: .alwaysConfirm)
        let created = try await rig.client.call("create_port_forward", [
            "host_id": host.id.uuidString, "direction": "local_to_remote",
            "rules": [["listen_port": 15432, "dest_host": "db.internal", "dest_port": 5432]],
        ])
        let id = try #require(created.string("id"))
        #expect(created.json["enabled"] as? Bool == false)
        let enabling = Task { try await rig.client.call("set_port_forward_enabled", ["forward_id": id, "enabled": true]) }
        #expect(await eventually { rig.approvals.pending.count == 1 })
        let card = try #require(rig.approvals.pending.first)
        guard case .forward(let forward) = card.subject else {
            Issue.record("Expected a forward card")
            return
        }
        #expect(forward.rules == [AIForwardRule(listenPort: 15432, destHost: "db.internal", destPort: 5432)])
        rig.approvals.decide(card.id, .reject)
        let refused = try await enabling.value
        #expect(refused.isError)
        #expect(try await rig.environment.forwards.get(UUID(uuidString: id)!).enabled == false)
        await rig.stop()
    }

    // The scenarios of TermosAI's AdapterConformance.md, each in a fresh app.
    @Test func adapterConformance() async throws {
        let failures = try await AIAdapterConformance.failures { scenario in
            try await Task { @MainActor in
                let rig = try await AIRig.make()
                do {
                    let passed = try await Self.exercise(scenario, rig)
                    await rig.stop()
                    return passed
                } catch {
                    await rig.stop()
                    Issue.record(error, "\(scenario)")
                    throw error
                }
            }.value
        }
        #expect(failures.isEmpty, "\(failures)")
    }

    /// Records the checks that failed, so a failing scenario says why.
    static func passes(_ scenario: AIAdapterConformance.Scenario, _ checks: KeyValuePairs<String, Bool>) -> Bool {
        let failed = checks.filter { !$0.value }.map(\.key)
        if !failed.isEmpty { Issue.record("\(scenario): \(failed.joined(separator: ", "))") }
        return failed.isEmpty
    }

    static func forward(_ rig: AIRig, _ host: HostSnapshot, port: Int) async throws -> UUID {
        let created = try await rig.client.call("create_port_forward", [
            "host_id": host.id.uuidString, "direction": "local_to_remote",
            "rules": [["listen_port": port, "dest_host": "db", "dest_port": 5432]],
        ])
        guard let id = created.string("id").flatMap(UUID.init(uuidString:)) else { throw AIMCPClient.Failure.malformed(created.text) }
        return id
    }

    static func exercise(_ scenario: AIAdapterConformance.Scenario, _ rig: AIRig) async throws -> Bool {
        switch scenario {
        case .trustedConnection:
            let host = try await rig.host("web", trusted: false)
            let connecting = Task { try await rig.client.call("ssh_connect", ["host_id": host.id.uuidString]) }
            let asked = await eventually { !rig.center.sessions.waitingSessions.isEmpty }
            let nothingYet = rig.transport.deliveries.get().isEmpty
            rig.center.sessions.waitingSessions.first?.command.answer(.trust)
            let result = try await connecting.value
            return passes(scenario, [
                "asked": asked, "no credential before trust": nothingYet, "connected": !result.isError,
                "delivered after trust": rig.transport.deliveredPasswords == ["hunter2"],
            ])

        case .changedHostKey:
            let host = try await rig.host("web")
            let id = try await forward(rig, host, port: 15433)
            rig.transport.offer("10.0.0.5", key: "key-2")
            let connect = try await rig.client.call("ssh_connect", ["host_id": host.id.uuidString])
            let enabled = try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])
            let stored = try await rig.environment.forwards.get(id)
            return passes(scenario, [
                "connect fails": connect.isError, "names the key": connect.text.contains("host_key"),
                "enable fails": enabled.isError, "forward stays off": !stored.enabled,
                "no credential": rig.transport.deliveries.get().isEmpty,
                "trust unchanged": rig.transport.trusted.get()["10.0.0.5:22"] == "key-1",
            ])

        case .firstUseForward:
            let host = try await rig.host("web", trusted: false)
            let id = try await forward(rig, host, port: 15434)
            let enabled = try await rig.client.call("set_port_forward_enabled", ["forward_id": id.uuidString, "enabled": true])
            let waiting = enabled.string("status") == "waiting_for_user"
            let nothingYet = rig.transport.deliveries.get().isEmpty
            rig.environment.sessions.forwards.answer(.trust, for: id)
            let active = await eventually {
                if case .active = rig.environment.sessions.forwards.state(of: id) { true } else { false }
            }
            return passes(scenario, [
                "waits for the user": waiting, "no credential before trust": nothingYet, "active after trust": active,
                "delivered after trust": rig.transport.deliveredPasswords == ["hunter2"],
            ])

        case .changedEndpoint:
            let host = try await rig.host("web")
            let edit = try await rig.client.call("update_host", ["host_id": host.id.uuidString, "hostname": "10.0.0.99"])
            rig.transport.trust("10.0.0.99")
            let stored = try await rig.environment.hosts.get(host.id)
            _ = try? await rig.connect(host)
            return passes(scenario, [
                "edit accepted": !edit.isError, "login detached": stored.authMethod == .ask && !stored.hasPassword,
                "password kept aside": try await rig.environment.savedPasswords.list().count == 1,
                "user name kept": stored.username == "deploy",
                "old password not sent": !rig.transport.deliveredPasswords.contains("hunter2"),
            ])

        case .repeatedEndpoint:
            let host = try await rig.host("web")
            let edit = try await rig.client.call("update_host", ["host_id": host.id.uuidString, "hostname": "10.0.0.5", "label": "web-2"])
            let stored = try await rig.environment.hosts.get(host.id)
            _ = try await rig.connect(host)
            return passes(scenario, [
                "edit accepted": !edit.isError, "login kept": stored.authMethod == .password && stored.hasPassword,
                "label changed": stored.label == "web-2", "password sent": rig.transport.deliveredPasswords == ["hunter2"],
            ])

        case .credentialRotation:
            rig.transport.execHandler.set { _ in FakeExecStream(stdout: ["pw=old-secret pw=new-secret\n"]) }
            let host = try await rig.host("web", password: "old-secret")
            let session = try await rig.connect(host)
            let first = try await rig.run(session, "sudo cat /etc/shadow", deciding: .allowOnce)
            var rotated = HostEdit(try await rig.environment.hosts.get(host.id))
            rotated.password = .set("new-secret")
            _ = try await rig.environment.hosts.update(host.id, rotated)
            let second = try await rig.run(session, "sudo cat /etc/shadow", deciding: .allowOnce)
            let stdin = rig.transport.connections.get().flatMap { $0.streams.get().map(\.stream.input) }
            rig.secrets.broken.set(true)
            let broken = try await rig.run(session, "sudo true", deciding: .allowOnce)
            rig.secrets.broken.set(false)
            let firstOutput = first.string("output") ?? ""
            let secondOutput = second.string("output") ?? ""
            return passes(scenario, [
                "stdin per snapshot": stdin.count == 2 && stdin[0].hasSuffix("}\nold-secret\n")
                    && stdin[1].hasSuffix("}\nnew-secret\n") && !stdin[1].contains("old-secret"),
                "first redacts old": !firstOutput.contains("old-secret"), "first keeps new": firstOutput.contains("new-secret"),
                "second redacts new": !secondOutput.contains("new-secret"),
                "unusable snapshot fails": broken.isError,
            ])

        case .sudoStandardInput:
            rig.transport.execHandler.set { _ in FakeExecStream(stdout: ["done hunter2\n"]) }
            let host = try await rig.host("web")
            let session = try await rig.connect(host)
            let result = try await rig.run(session, "sudo systemctl restart nginx", deciding: .allowOnce)
            guard let stream = rig.transport.connections.get().flatMap({ $0.streams.get() }).last else { return false }
            let watch = rig.center.sessions.session(session)
            let logged = rig.center.activity.entries.map(\.detail).joined() + (watch?.transcript.map(\.text).joined() ?? "")
            return passes(scenario, [
                "command has no password": !stream.command.contains("hunter2"),
                "sudo reads stdin": stream.stream.input.contains("sudo -S -p ''"),
                "command kept": stream.stream.input.contains("eval 'sudo systemctl restart nginx' </dev/null"),
                "password only after the script": stream.stream.input.hasSuffix("\n}\nhunter2\n")
                    && stream.stream.input.components(separatedBy: "hunter2").count == 2,
                "result redacted": !result.text.contains("hunter2"), "log redacted": !logged.contains("hunter2"),
            ])

        case .chunkedRedaction:
            rig.transport.execHandler.set { _ in FakeExecStream(stdout: [Data("token: hun".utf8), Data("ter2 end\n".utf8)]) }
            let host = try await rig.host("web")
            let session = try await rig.connect(host)
            let result = try await rig.run(session, "env")
            let output = result.string("output") ?? ""
            return passes(scenario, [
                "marker": output.contains("[redacted]"), "no secret": !output.contains("hunter2"), "rest kept": output.contains("end"),
            ])

        case .generationStop:
            rig.transport.execHandler.set { _ in FakeExecStream(stdout: ["x"], hold: true) }
            let host = try await rig.host("web")
            let created = try await rig.environment.forwards.create(NewForward(
                name: "user", hostID: host.id, kind: .local,
                rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 15435, destinationHost: "localhost", destinationPort: 5432)]))
            let userForward = try await rig.environment.forwards.setEnabled(true, for: created.id)
            rig.environment.sessions.forwards.intentChanged(userForward)
            let forwardActive = await eventually {
                if case .active = rig.environment.sessions.forwards.state(of: created.id) { true } else { false }
            }
            let session = try await rig.connect(host)
            let running = Task { try? await rig.run(session, "sleep 600") }
            let started = await eventually { rig.center.sessions.session(session)?.isRunning == true }
            await rig.center.configurationChanged(enabled: false, port: rig.client.port)
            _ = await running.value
            let released = await eventually { rig.center.sessions.session(session) == nil }
            let held = rig.transport.connections.get().flatMap { $0.streams.get() }.first { $0.stream.input.contains("sleep 600") }
            let stops = rig.transport.connections.get().flatMap { $0.scripts.get() }
            let stillActive: Bool = if case .active = rig.environment.sessions.forwards.state(of: created.id) { true } else { false }
            return passes(scenario, [
                "user forward active": forwardActive, "command started": started, "owned session released": released,
                "command cancelled": held?.stream.cancelled.get() == true,
                "process group stopped on the server": stops.count == 1 && stops[0].contains("kill -TERM $t"),
                "user forward still active": stillActive,
                "connection still open": rig.transport.connections.get().contains { $0.alive.get() },
            ])

        case .revokedDownload:
            let host = try await rig.host("web")
            rig.transport.sftp.setFile("/home/tester/big.bin", Data(repeating: 7, count: 8_000_000))
            rig.transport.sftp.dataDelay = .milliseconds(50)
            let directory = try workspaceTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let source = directory.appendingPathComponent("up.bin")
            try Data(repeating: 0x75, count: 8_000_000).write(to: source)
            let session = try await rig.connect(host)
            let client = rig.client
            let upload = Task { [source] in
                try await client.call("ssh_upload", [
                    "session_id": session.uuidString, "remote_path": "/home/tester/up.bin", "local_path": source.path,
                ])
            }
            let download = Task { [directory] in
                try await client.call("ssh_download", [
                    "session_id": session.uuidString, "remote_path": "/home/tester/big.bin",
                    "local_path": directory.appendingPathComponent("down.bin").path,
                ])
            }
            let staging = await eventually {
                rig.transport.sftp.allPaths(under: "/home/tester").contains { $0.hasSuffix(".sftp-part") }
            }
            try await rig.edit(host) { $0.aiConfirmation = .alwaysConfirm }
            let downloaded = try await download.value
            let uploaded = try await upload.value
            let remoteLeftovers = rig.transport.sftp.allPaths(under: "/home/tester").filter { $0.hasSuffix(".sftp-part") }
            let localFiles = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return passes(scenario, [
                "upload staged": staging, "download stopped": downloaded.isError, "upload stopped": uploaded.isError,
                "no remote staging": remoteLeftovers.isEmpty, "nothing published": rig.transport.sftp.data("/home/tester/up.bin") == nil,
                "no local file": localFiles == ["up.bin"],
            ])
        }
    }
}
