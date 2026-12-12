import Foundation
import Testing

@testable import TermosAI

final actor FakeStore: AIHostDirectory, AIGroupDirectory, AIForwardDirectory {
    var hosts: [UUID: AIHost] = [:]
    var groups: [UUID: AIGroup] = [:]
    var forwards: [UUID: AIForward] = [:]

    func insertHost(_ host: AIHost) { hosts[host.id] = host }

    func insertForward(_ forward: AIForward) { forwards[forward.id] = forward }

    func listHosts() async throws -> [AIHost] { Array(hosts.values) }

    func getHost(id: UUID) async throws -> AIHost? { hosts[id] }

    func createHost(_ draft: AINewHost) async throws -> AIHost {
        let host = AIHost(
            label: draft.label, hostname: draft.hostname, port: draft.port,
            username: draft.username, groupID: draft.groupID,
            groupName: draft.groupID.flatMap { groups[$0]?.name },
            exposedToAI: true)
        hosts[host.id] = host
        return host
    }

    func updateHost(id: UUID, edit: AIHostEdit) async throws -> AIHost? {
        guard var host = hosts[id] else { return nil }
        if let label = edit.label { host.label = label }
        if let hostname = edit.hostname { host.hostname = hostname }
        if let port = edit.port { host.port = port }
        if let username = edit.username { host.username = username }
        if let groupID = edit.groupID {
            host.groupID = groupID
            host.groupName = groupID.flatMap { groups[$0]?.name }
        }
        if let operatingSystem = edit.operatingSystem { host.operatingSystem = operatingSystem }
        hosts[id] = host
        return host
    }

    func deleteHost(id: UUID) async throws -> Bool {
        hosts.removeValue(forKey: id) != nil
    }

    func moveHost(id: UUID, groupID: UUID?) async throws -> AIHost? {
        guard var host = hosts[id] else { return nil }
        host.groupID = groupID
        host.groupName = groupID.flatMap { groups[$0]?.name }
        hosts[id] = host
        return host
    }

    func listGroups() async throws -> [AIGroup] { Array(groups.values) }

    func createGroup(_ draft: AINewGroup) async throws -> AIGroup {
        let group = AIGroup(name: draft.name, symbol: draft.symbol)
        groups[group.id] = group
        return group
    }

    func deleteGroup(id: UUID) async throws -> Bool {
        guard groups.removeValue(forKey: id) != nil else { return false }
        for key in hosts.keys where hosts[key]?.groupID == id {
            hosts[key]?.groupID = nil
            hosts[key]?.groupName = nil
        }
        return true
    }

    func listForwards() async throws -> [AIForward] { Array(forwards.values) }

    func createForward(_ draft: AINewForward) async throws -> AIForward {
        let forward = AIForward(
            name: draft.name, direction: draft.direction, hostID: draft.hostID,
            status: "inactive", rules: draft.rules)
        forwards[forward.id] = forward
        return forward
    }

    func deleteForward(id: UUID) async throws -> Bool {
        forwards.removeValue(forKey: id) != nil
    }

    func setForwardEnabled(id: UUID, enabled: Bool) async throws -> AIForward? {
        guard var forward = forwards[id] else { return nil }
        forward.enabled = enabled
        forwards[id] = forward
        return forward
    }
}

final actor FakeSessions: AISessionService, AITransferService {
    struct Session {
        var hostID: UUID
        var label: String
        var commands: [String] = []
    }

    var sessions: [UUID: Session] = [:]
    var output = AICommandOutput(output: "ok", exitCode: 0)
    var runError: String?
    var connectError: String?
    var downloadBytes: [UInt8] = Array("hello".utf8)
    var downloadError: String?
    var uploaded: [(sessionID: UUID, remotePath: String, bytes: [UInt8])] = []
    var downloaded: [(sessionID: UUID, remotePath: String, maxBytes: Int?)] = []

    func setOutput(_ output: AICommandOutput) { self.output = output }

    func setConnectError(_ message: String?) { connectError = message }

    func setDownloadBytes(_ bytes: [UInt8]) { downloadBytes = bytes }

    func setDownloadError(_ message: String?) { downloadError = message }

    func commands(for id: UUID) -> [String]? { sessions[id]?.commands }

    func connect(hostID: UUID) async throws -> AISessionInfo {
        if let connectError { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: connectError]) }
        let info = AISessionInfo(hostID: hostID, hostLabel: "host", state: "connected")
        sessions[info.id] = Session(hostID: hostID, label: "host")
        return info
    }

    func run(sessionID: UUID, command: String) async throws -> AICommandOutput {
        guard var session = sessions[sessionID] else {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "no session"])
        }
        session.commands.append(command)
        sessions[sessionID] = session
        if let runError {
            throw NSError(domain: "test", code: 3, userInfo: [NSLocalizedDescriptionKey: runError])
        }
        return output
    }

    func disconnect(sessionID: UUID) async throws {
        sessions.removeValue(forKey: sessionID)
    }

    func listSessions() async -> [AISessionInfo] {
        sessions.map { AISessionInfo(id: $0.key, hostID: $0.value.hostID, hostLabel: $0.value.label) }
    }

    func upload(sessionID: UUID, remotePath: String, contents: [UInt8]) async throws -> Int {
        uploaded.append((sessionID, remotePath, contents))
        return contents.count
    }

    func download(sessionID: UUID, remotePath: String, maxBytes: Int?) async throws -> [UInt8] {
        downloaded.append((sessionID, remotePath, maxBytes))
        if let downloadError {
            throw NSError(domain: "test", code: 4, userInfo: [NSLocalizedDescriptionKey: downloadError])
        }
        if let maxBytes { return Array(downloadBytes.prefix(maxBytes)) }
        return downloadBytes
    }
}

final actor FakeGate: AIApprovalGate {
    enum Mode: Sendable {
        case auto(AIApprovalDecision)
        case manual
    }

    var mode: Mode = .auto(.allowOnce)
    var received: [AIApprovalRequest] = []
    var continuations: [UUID: CheckedContinuation<AIApprovalDecision, Never>] = [:]

    func requestApproval(_ request: AIApprovalRequest) async -> AIApprovalDecision {
        received.append(request)
        switch mode {
        case .auto(let decision):
            return decision
        case .manual:
            return await withCheckedContinuation { continuations[request.id] = $0 }
        }
    }

    func resolve(_ id: UUID, _ decision: AIApprovalDecision) async {
        for _ in 0..<500 {
            if continuations[id] != nil { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        continuations[id]?.resume(returning: decision)
        continuations.removeValue(forKey: id)
    }

    func setMode(_ mode: Mode) { self.mode = mode }

    func waitForRequestCount(_ count: Int) async {
        for _ in 0..<200 {
            if received.count >= count { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

struct MappingRedactor: AISecretRedactor, Sendable {
    var secret: String
    func redact(_ text: String) -> String {
        text.replacingOccurrences(of: secret, with: "[redacted]")
    }
}

struct TestFixtures: Sendable {
    var store: FakeStore
    var sessions: FakeSessions
    var gate: FakeGate
    var executor: AIToolExecutor

    static func make(
        executorConfiguration: AIToolExecutor.Configuration = AIToolExecutor.Configuration(),
        redactor: any AISecretRedactor = AIPassThroughRedactor()
    ) -> TestFixtures {
        let store = FakeStore()
        let sessions = FakeSessions()
        let gate = FakeGate()
        let executor = AIToolExecutor(
            dependencies: AIToolDependencies(
                hosts: store, groups: store, forwards: store,
                sessions: sessions, transfers: sessions,
                approvals: gate, redactor: redactor),
            configuration: executorConfiguration)
        return TestFixtures(store: store, sessions: sessions, gate: gate, executor: executor)
    }
}

func call(
    _ executor: AIToolExecutor, _ name: String, _ arguments: [String: Any] = [:]
) async throws -> AIToolResult {
    let data = try JSONSerialization.data(withJSONObject: arguments)
    return await executor.callTool(name: name, arguments: data)
}

func payload(_ result: AIToolResult) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(result.text.utf8))
}

func object(_ result: AIToolResult) throws -> [String: Any] {
    let value = try payload(result)
    return try #require(value as? [String: Any])
}

func array(_ result: AIToolResult) throws -> [[String: Any]] {
    let value = try payload(result)
    return try #require(value as? [[String: Any]])
}

func seedHost(
    _ fixtures: TestFixtures, label: String = "web",
    policy: AICommandPolicy = .confirmEach, exposed: Bool = true
) async -> AIHost {
    let host = AIHost(label: label, hostname: "example.com", commandPolicy: policy, exposedToAI: exposed)
    await fixtures.store.insertHost(host)
    return host
}
