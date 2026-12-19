import Foundation
import Synchronization
import Testing

@testable import TermosAI

/// A clock that only moves when a test advances it.
final class ManualClock: AIClock, Sendable {
    private struct Sleeper {
        var id: UUID
        var deadline: Duration
        var continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var elapsed: Duration = .zero
        var sleepers: [Sleeper] = []
    }

    private let state = Mutex(State())
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func now() -> Date {
        state.withLock { start.addingTimeInterval(Double($0.elapsed.components.seconds)) }
    }

    func monotonicTime() -> Duration { state.withLock { $0.elapsed } }

    func sleep(until deadline: Duration) async throws {
        let id = UUID()
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self.cancelSleeper(id)
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let pending = state.withLock { state -> Bool in
                    guard deadline > state.elapsed else { return false }
                    state.sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return true
                }
                if !pending { continuation.resume() }
                else if Task.isCancelled { cancelSleeper(id) }
            }
        } onCancel: {
            self.cancelSleeper(id)
        }
    }

    private func cancelSleeper(_ id: UUID) {
        let sleeper = state.withLock { state -> Sleeper? in
            guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else { return nil }
            return state.sleepers.remove(at: index)
        }
        sleeper?.continuation.resume(throwing: CancellationError())
    }

    /// Moves time forward and wakes every sleeper whose deadline has passed.
    func advance(by duration: Duration, wakeSleepers: Bool = true) {
        let due = state.withLock { state -> [Sleeper] in
            state.elapsed += duration
            guard wakeSleepers else { return [] }
            let due = state.sleepers.filter { $0.deadline <= state.elapsed }
            state.sleepers.removeAll { $0.deadline <= state.elapsed }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }

    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    /// Time left on every pending sleep, soonest first.
    var remaining: [Duration] {
        state.withLock { state in state.sleepers.map { $0.deadline - state.elapsed }.sorted() }
    }

    /// Returns once at least `count` tasks are waiting on the clock.
    func waitForSleepers(_ count: Int = 1) async {
        await eventually("clock sleepers") { self.sleeperCount >= count }
    }
}

/// Approval gate driven by the test: it holds every request until `resolve` is called.
final actor FakeGate: AIApprovalGate {
    private(set) var received: [AIApprovalRequest] = []
    private(set) var cancelled: Set<UUID> = []
    private var waiting: [UUID: CheckedContinuation<AIApprovalDecision, Never>] = [:]
    var automatic: AIApprovalDecision?

    func setAutomatic(_ decision: AIApprovalDecision?) { automatic = decision }

    func present(_ request: AIApprovalRequest) async -> AIApprovalDecision {
        received.append(request)
        if let automatic { return automatic }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            markCancelled(request.id)
        }
        defer { watchdog.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting[request.id] = $0 }
        } onCancel: {
            Task { await self.markCancelled(request.id) }
        }
    }

    private func markCancelled(_ id: UUID) {
        cancelled.insert(id)
        waiting.removeValue(forKey: id)?.resume(returning: .reject)
    }

    func resolve(_ id: UUID, _ decision: AIApprovalDecision) {
        waiting.removeValue(forKey: id)?.resume(returning: decision)
    }

    func waitForRequests(_ count: Int) async {
        await eventually("approval cards") { self.received.count >= count }
    }

    func waitForCancellations(_ count: Int) async {
        await eventually("cancelled approval cards") { self.cancelled.count >= count }
    }
}

/// Holds a call until the test releases it.
final actor Latch {
    private var open = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var arrived = 0

    func pass() async {
        arrived += 1
        if open { return }
        let id = UUID()
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let waiter = waiters.removeValue(forKey: id) else { return }
            Issue.record("Latch was not released")
            waiter.resume()
        }
        defer { watchdog.cancel() }
        await withCheckedContinuation { waiters[id] = $0 }
    }

    func waitForArrival(_ count: Int = 1) async {
        await eventually("latch arrivals") { self.arrived >= count }
    }

    func release() {
        open = true
        waiters.values.forEach { $0.resume() }
        waiters.removeAll()
    }
}

struct FakeFailure: Error {}

/// One actor plays the whole app, so every visibility check and action is one isolated step, as
/// the protocol contract requires.
final actor FakeApp: AIHostDirectory, AIGroupDirectory, AIForwardDirectory, AISessionService,
    AITransferService
{
    struct HostEntry {
        var host: AIHost
        var exposed: Bool
        var revision: UInt64 = 1
        var credentialsDetached = false
    }

    struct GroupEntry {
        var group: AIGroup
        var assignable: Bool
    }

    struct Session {
        var hostID: UUID
        var commands: [String] = []
        var owner: UUID?
    }

    private(set) var hostEntries: [UUID: HostEntry] = [:]
    private(set) var groupEntries: [UUID: GroupEntry] = [:]
    private(set) var forwards: [UUID: AIForward] = [:]
    private(set) var sessions: [UUID: Session] = [:]
    private(set) var log: [String] = []
    private var revisionCounter: UInt64 = 1

    var createdHostsExposed = false
    var secrets: [String] = []
    var runChunks: [Data] = [Data("ok".utf8)]
    var exitCode: Int? = 0
    var runFailure: AIServiceFailure?
    var runLatch: Latch?
    var connectFailure: AIServiceFailure?
    var downloadContent = Data("hello".utf8)
    var downloadChunkSize = 4
    var downloadIgnoresSinkErrors = false
    var downloadReportsBytes: Int64?
    var uploadChunkSize = 64 * 1024
    var uploadOutcome: AITransferOutcome?
    var autoRunTransfersLocalFiles = false
    /// The platform sessions report, as the probe of their connection found it.
    var sessionPlatform: AIRemotePlatform?
    var sessionOS: String?
    var offersSudoPriming = false
    var transferLatch: Latch?
    var transferProgress: AITransferProgress?
    private(set) var uploads: [(request: AIUploadRequest, data: Data, reads: [Int])] = []
    private(set) var downloads: [AIDownloadRequest] = []
    private(set) var abandoned: [AIAbandonedTransfer] = []
    private(set) var saves: [(id: UUID, failure: AIServiceFailure?)] = []
    private(set) var disconnectAllCount = 0
    var disconnectLatch: Latch?

    // MARK: Test controls

    func configure(_ change: @Sendable (isolated FakeApp) -> Void) { change(self) }

    @discardableResult
    func addHost(
        label: String = "web", policy: AICommandPolicy = .confirmEach, exposed: Bool = true,
        group: UUID? = nil, os: String = "", platform: AIRemotePlatform? = nil, authMethod: AIAuthMethod = .ask
    ) -> AIHost {
        let host = AIHost(
            label: label, hostname: "example.com", authMethod: authMethod, groupID: group,
            groupName: group.flatMap { groupEntries[$0]?.group.name }, operatingSystem: os, commandPolicy: policy,
            platform: platform)
        hostEntries[host.id] = HostEntry(host: host, exposed: exposed)
        return host
    }

    func expose(_ id: UUID, _ exposed: Bool) { hostEntries[id]?.exposed = exposed }

    @discardableResult
    func addGroup(name: String = "g", assignable: Bool = false) -> AIGroup {
        let group = AIGroup(name: name)
        groupEntries[group.id] = GroupEntry(group: group, assignable: assignable)
        return group
    }

    func addForward(host: UUID, name: String = "f") -> AIForward {
        let forward = AIForward(name: name, hostID: host)
        forwards[forward.id] = forward
        return forward
    }

    func setExposed(_ host: UUID, _ exposed: Bool) {
        hostEntries[host]?.exposed = exposed
        bump(host)
        if !exposed { sessions = sessions.filter { $0.value.hostID != host } }
    }

    func setPolicy(_ host: UUID, _ policy: AICommandPolicy) {
        hostEntries[host]?.host.commandPolicy = policy
        bump(host)
    }

    private func bump(_ host: UUID) {
        revisionCounter += 1
        hostEntries[host]?.revision = revisionCounter
    }

    func snapshot() -> (hosts: [UUID: AIHost], groups: [UUID: AIGroup], forwards: [UUID: AIForward]) {
        (hostEntries.mapValues(\.host), groupEntries.mapValues(\.group), forwards)
    }

    func commands(for session: UUID) -> [String] { sessions[session]?.commands ?? [] }

    func clearLog() { log.removeAll() }

    func openSession(host: UUID) -> UUID {
        let id = UUID()
        sessions[id] = Session(hostID: host)
        return id
    }

    private func visible(_ id: UUID) -> HostEntry? {
        hostEntries[id].flatMap { $0.exposed ? $0 : nil }
    }

    private func isVisible(group id: UUID) -> Bool {
        guard let entry = groupEntries[id] else { return false }
        return entry.assignable || hostEntries.values.contains { $0.exposed && $0.host.groupID == id }
    }

    private func visibleCount(_ group: UUID) -> Int {
        hostEntries.values.filter { $0.exposed && $0.host.groupID == group }.count
    }

    // MARK: Hosts

    func listHosts() async throws(AIServiceFailure) -> [AIHost] {
        log.append("listHosts")
        return hostEntries.values.filter(\.exposed).map(\.host)
    }

    func host(id: UUID) async throws(AIServiceFailure) -> AIHost? {
        log.append("host")
        return visible(id)?.host
    }

    func createHost(_ draft: AINewHost) async throws(AIServiceFailure) -> AICreateHostOutcome {
        log.append("createHost")
        if let group = draft.groupID, !isVisible(group: group) { return .groupNotFound }
        let host = AIHost(
            label: draft.label, hostname: draft.hostname, port: draft.port, username: draft.username,
            authMethod: draft.authMethod, groupID: draft.groupID, groupName: draft.groupID.flatMap { groupEntries[$0]?.group.name })
        hostEntries[host.id] = HostEntry(host: host, exposed: createdHostsExposed)
        return .created(AICreatedHost(host: host, exposedToAI: createdHostsExposed))
    }

    @discardableResult
    func addSection(_ name: String, to group: UUID) -> AIGroupSection {
        let section = AIGroupSection(name: name)
        groupEntries[group]?.group.sections.append(section)
        return section
    }

    private func apply(section change: AISectionChange, movedFrom group: UUID?, to host: inout AIHost) -> Bool {
        switch change {
        case .unchanged:
            if host.groupID != group {
                host.sectionID = nil
                host.sectionName = nil
            }
            return true
        case .clear:
            host.sectionID = nil
            host.sectionName = nil
            return true
        case .section(let id):
            guard let group = host.groupID,
                  let section = groupEntries[group]?.group.sections.first(where: { $0.id == id }) else { return false }
            host.sectionID = section.id
            host.sectionName = section.name
            return true
        }
    }

    private func apply(group change: AIGroupChange, to host: inout AIHost) -> Bool {
        switch change {
        case .unchanged: return true
        case .ungroup:
            host.groupID = nil
            host.groupName = nil
            return true
        case .group(let id):
            guard isVisible(group: id) else { return false }
            host.groupID = id
            host.groupName = groupEntries[id]?.group.name
            return true
        }
    }

    func updateHost(id: UUID, edit: AIHostEdit) async throws(AIServiceFailure) -> AIHostEditOutcome {
        log.append("updateHost")
        guard var entry = visible(id) else { return .hostNotFound }
        let previousGroup = entry.host.groupID
        guard apply(group: edit.group, to: &entry.host) else { return .groupNotFound }
        guard apply(section: edit.section, movedFrom: previousGroup, to: &entry.host) else { return .sectionNotFound }
        let detaches = edit.changesEndpoint(of: entry.host)
        if let method = edit.authMethod, !detaches, method != entry.host.authMethod,
           [.password, .key].contains(entry.host.authMethod) {
            return .loginLocked
        }
        if detaches {
            entry.credentialsDetached = true
            entry.host.authMethod = edit.authMethod ?? .ask
        } else if let method = edit.authMethod {
            entry.host.authMethod = method
        }
        if let label = edit.label { entry.host.label = label }
        if let hostname = edit.hostname { entry.host.hostname = hostname }
        if let port = edit.port { entry.host.port = port }
        if let username = edit.username { entry.host.username = username }
        if let os = edit.operatingSystem { entry.host.operatingSystem = os }
        hostEntries[id] = entry
        return .updated(entry.host)
    }

    func deleteHost(id: UUID) async throws(AIServiceFailure) -> Bool {
        log.append("deleteHost")
        guard visible(id) != nil else { return false }
        hostEntries[id] = nil
        sessions = sessions.filter { $0.value.hostID != id }
        return true
    }

    func moveHost(id: UUID, group: AIGroupChange, section: AISectionChange) async throws(AIServiceFailure) -> AIHostEditOutcome {
        log.append("moveHost")
        guard var entry = visible(id) else { return .hostNotFound }
        let previousGroup = entry.host.groupID
        guard apply(group: group, to: &entry.host) else { return .groupNotFound }
        guard apply(section: section, movedFrom: previousGroup, to: &entry.host) else { return .sectionNotFound }
        hostEntries[id] = entry
        return .updated(entry.host)
    }

    // MARK: Groups

    func listGroups() async throws(AIServiceFailure) -> [AIGroup] {
        log.append("listGroups")
        return groupEntries.keys.filter(isVisible(group:)).compactMap { id in
            groupEntries[id].map { entry in
                var group = entry.group
                group.visibleHostCount = visibleCount(id)
                return group
            }
        }
    }

    func createGroup(_ draft: AINewGroup) async throws(AIServiceFailure) -> AIGroup {
        log.append("createGroup")
        let group = AIGroup(name: draft.name, symbol: draft.symbol)
        groupEntries[group.id] = GroupEntry(group: group, assignable: true)
        return group
    }

    func deleteGroup(id: UUID) async throws(AIServiceFailure) -> Bool {
        log.append("deleteGroup")
        guard isVisible(group: id) else { return false }
        for key in hostEntries.keys where hostEntries[key]?.host.groupID == id && hostEntries[key]?.exposed == true {
            hostEntries[key]?.host.groupID = nil
            hostEntries[key]?.host.groupName = nil
        }
        if hostEntries.values.contains(where: { $0.host.groupID == id }) {
            groupEntries[id]?.assignable = false
        } else {
            groupEntries[id] = nil
        }
        return true
    }

    // MARK: Forwards

    func listForwards() async throws(AIServiceFailure) -> [AIForward] {
        log.append("listForwards")
        return forwards.values.filter { visible($0.hostID) != nil }
    }

    func createForward(_ draft: AINewForward) async throws(AIServiceFailure) -> AICreateForwardOutcome {
        log.append("createForward")
        guard visible(draft.hostID) != nil else { return .hostNotFound }
        let forward = AIForward(
            name: draft.name, direction: draft.direction, hostID: draft.hostID, rules: draft.rules)
        forwards[forward.id] = forward
        return .created(forward)
    }

    func deleteForward(id: UUID) async throws(AIServiceFailure) -> Bool {
        log.append("deleteForward")
        guard let forward = forwards[id], visible(forward.hostID) != nil else { return false }
        forwards[id] = nil
        return true
    }

    func setForwardEnabled(id: UUID, enabled: Bool) async throws(AIServiceFailure) -> AIForward? {
        log.append("setForwardEnabled")
        guard var forward = forwards[id], visible(forward.hostID) != nil else { return nil }
        forward.enabled = enabled
        forwards[id] = forward
        return forward
    }

    // MARK: Sessions

    func connect(hostID: UUID, owner: UUID) async -> AIConnectOutcome {
        log.append("connect")
        guard let entry = visible(hostID) else { return .hostNotFound }
        if let connectFailure { return .failed(connectFailure) }
        let info = AISessionInfo(
            hostID: hostID, hostLabel: entry.host.label, platform: sessionPlatform, operatingSystem: sessionOS)
        sessions[info.id] = Session(hostID: hostID, owner: owner)
        return .connected(info)
    }

    func authority(for sessionID: UUID) async -> AISessionAuthority? {
        log.append("authority")
        guard let session = sessions[sessionID], let entry = visible(session.hostID) else { return nil }
        return AISessionAuthority(
            session: AISessionInfo(
                id: sessionID, hostID: entry.host.id, hostLabel: entry.host.label, platform: sessionPlatform,
                operatingSystem: sessionOS),
            policy: entry.host.commandPolicy, revision: entry.revision, offersSudoPriming: offersSudoPriming,
            autoRunTransfersLocalFiles: autoRunTransfersLocalFiles)
    }

    func run(
        _ request: AIRunRequest, makeOutput: @Sendable (AICredentialSnapshot) -> any AIOutputSink
    ) async -> AIRunOutcome {
        log.append("run")
        if let runLatch { await runLatch.pass() }
        guard let session = sessions[request.sessionID], let entry = visible(session.hostID) else {
            return .notFound
        }
        guard entry.revision == request.revision else { return .stale }
        sessions[request.sessionID]?.commands.append(request.command)
        let output = makeOutput(AICredentialSnapshot(redactionValues: secrets))
        for chunk in runChunks { output.write(chunk) }
        if let runFailure { return .failed(runFailure) }
        return .finished(exitCode: exitCode)
    }

    func disconnect(sessionID: UUID) async -> Bool {
        log.append("disconnect")
        guard let session = sessions[sessionID], visible(session.hostID) != nil else { return false }
        sessions[sessionID] = nil
        return true
    }

    func listSessions() async -> [AISessionInfo] {
        log.append("listSessions")
        return sessions.compactMap { id, session in
            visible(session.hostID).map {
                AISessionInfo(id: id, hostID: session.hostID, hostLabel: $0.host.label, platform: sessionPlatform)
            }
        }
    }

    func disconnectOwned(by owner: UUID) async {
        disconnectAllCount += 1
        if let disconnectLatch { await disconnectLatch.pass() }
        sessions = sessions.filter { $0.value.owner != owner }
    }

    // MARK: Transfers

    func upload(_ request: AIUploadRequest, source: any AIByteSource) async -> AITransferOutcome {
        log.append("upload")
        if let transferLatch { await transferLatch.pass() }
        if Task.isCancelled { return .failed(.cancelled) }
        guard let session = sessions[request.sessionID], let entry = visible(session.hostID) else {
            return .notFound
        }
        guard entry.revision == request.revision else { return .stale }
        var data = Data()
        var reads: [Int] = []
        do throws(AIServiceFailure) {
            while true {
                let chunk = try await source.read(maxLength: uploadChunkSize)
                if chunk.isEmpty { break }
                reads.append(chunk.count)
                data.append(chunk)
            }
        } catch {
            return .failed(error)
        }
        uploads.append((request, data, reads))
        return uploadOutcome ?? .completed(bytes: Int64(data.count))
    }

    func download(_ request: AIDownloadRequest, sink: any AIByteSink) async -> AITransferOutcome {
        log.append("download")
        downloads.append(request)
        if let transferLatch { await transferLatch.pass() }
        if Task.isCancelled { return .failed(.cancelled) }
        guard let session = sessions[request.sessionID], let entry = visible(session.hostID) else {
            return .notFound
        }
        guard entry.revision == request.revision else { return .stale }
        var offset = 0
        var failure: AIServiceFailure?
        while offset < downloadContent.count {
            let end = min(downloadContent.count, offset + downloadChunkSize)
            do throws(AIServiceFailure) {
                try await sink.write(downloadContent[offset..<end])
            } catch {
                failure = error
                if !downloadIgnoresSinkErrors { break }
            }
            offset = end
        }
        if let failure, !downloadIgnoresSinkErrors { return .failed(failure) }
        return .completed(bytes: downloadReportsBytes ?? Int64(downloadContent.count))
    }

    func saved(_ id: UUID, failure: AIServiceFailure?) async {
        saves.append((id, failure))
    }

    func progress(of id: UUID) async -> AITransferProgress? { transferProgress }

    func abandon(_ transfer: AIAbandonedTransfer) async {
        abandoned.append(transfer)
    }

}

struct Harness: Sendable {
    var app: FakeApp
    var gate: FakeGate
    var clock: ManualClock
    var executor: AIToolExecutor

    static func make(
        configuration: AIToolExecutor.Configuration = AIToolExecutor.Configuration()
    ) -> Harness {
        let app = FakeApp()
        let gate = FakeGate()
        let clock = ManualClock()
        let executor = AIToolExecutor(
            dependencies: AIToolDependencies(
                hosts: app, groups: app, forwards: app, sessions: app, transfers: app,
                approvals: gate),
            configuration: configuration, clock: clock)
        return Harness(app: app, gate: gate, clock: clock, executor: executor)
    }

    var dependencies: AIToolDependencies {
        AIToolDependencies(
            hosts: app, groups: app, forwards: app, sessions: app, transfers: app,
            approvals: gate)
    }

    /// Opens a session on a new host with the given policy.
    func session(
        policy: AICommandPolicy = .confirmEach, label: String = "web"
    ) async -> (host: AIHost, session: UUID) {
        let host = await app.addHost(label: label, policy: policy)
        let session = await app.openSession(host: host.id)
        return (host, session)
    }
}

func json(_ value: Any) throws -> AIJSONValue {
    try AIJSONParser.parse(JSONSerialization.data(withJSONObject: value))
}

func call(
    _ harness: Harness, _ name: String, _ arguments: [String: Any] = [:]
) async throws -> AIToolResult {
    switch await harness.executor.call(name: name, arguments: try json(arguments)) {
    case .result(let result): return result
    case .invalidParams(let message):
        Issue.record("invalid params for \(name): \(message)")
        return .failure(message)
    }
}

func callOutcome(
    _ harness: Harness, _ name: String, _ arguments: [String: Any] = [:]
) async throws -> AIToolCallOutcome {
    await harness.executor.call(name: name, arguments: try json(arguments))
}

func object(_ result: AIToolResult) throws -> [String: Any] {
    let value = try JSONSerialization.jsonObject(with: Data(result.text.utf8))
    return try #require(value as? [String: Any])
}

func array(_ result: AIToolResult) throws -> [[String: Any]] {
    let value = try JSONSerialization.jsonObject(with: Data(result.text.utf8))
    return try #require(value as? [[String: Any]])
}

func approvalID(_ result: AIToolResult) throws -> UUID {
    let fields = try object(result)
    #expect(fields["status"] as? String == "awaiting_user_approval")
    return try #require(UUID(uuidString: fields["approval_id"] as? String ?? ""))
}
