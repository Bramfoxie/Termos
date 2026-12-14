import CryptoKit
import Foundation

public protocol AIClock: Sendable {
    /// Wall time, used only to tell the user when a request expires.
    func now() -> Date
    /// Elapsed monotonic time from an arbitrary, fixed origin.
    func monotonicTime() -> Duration
    func sleep(until deadline: Duration) async throws
}

public extension AIClock {
    func sleep(for duration: Duration) async throws {
        try await sleep(until: monotonicTime() + duration)
    }
}

public struct AISystemClock: AIClock {
    private let origin = ContinuousClock.now

    public init() {}

    public func now() -> Date { Date() }

    public func monotonicTime() -> Duration { origin.duration(to: .now) }

    public func sleep(until deadline: Duration) async throws {
        try await ContinuousClock().sleep(until: origin.advanced(by: deadline))
    }
}

/// One exact operation. An approval is valid for this value and no other.
public struct AIOperation: Sendable, Hashable {
    public enum Source: Sendable, Hashable {
        case inline(byteCount: Int, sha256: String)
        case localFile(AILocalFile)
    }

    public enum Destination: Sendable, Hashable {
        case inline
        case localFile(AILocalFile)
    }

    public enum Kind: Sendable, Hashable {
        case command(String)
        case upload(remotePath: String, source: Source)
        case download(remotePath: String, destination: Destination)

        private enum Identity: Hashable {
            case command(Data)
            case upload(Data, Source)
            case download(Data, Destination)
        }

        private var identity: Identity {
            switch self {
            case .command(let command): .command(Data(command.utf8))
            case .upload(let path, let source): .upload(Data(path.utf8), source)
            case .download(let path, let destination): .download(Data(path.utf8), destination)
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

        public func hash(into hasher: inout Hasher) { hasher.combine(identity) }
    }

    public var hostID: UUID
    public var sessionID: UUID
    public var kind: Kind
    /// The saved password goes to sudo. Such an operation is approved one at a time, unless
    /// `.autoRun` covers it (`AISessionAuthority.autoRunPrimesSudo`).
    public var primesSudo: Bool

    var publicationScope: AIPublicationGate.Scope { .init(hostID: hostID, sessionID: sessionID) }

    public init(hostID: UUID, sessionID: UUID, kind: Kind, primesSudo: Bool = false) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.kind = kind
        self.primesSudo = primesSudo
    }

    /// Local file transfers are approved one at a time, unless `.autoRun` covers them
    /// (`AISessionAuthority.autoRunTransfersLocalFiles`).
    public var touchesLocalFile: Bool {
        switch kind {
        case .command: return false
        case .upload(_, .localFile), .download(_, .localFile): return true
        case .upload, .download: return false
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// True when sudo is run as a command: at the start or after a separator, a pipe or an
    /// opening parenthesis. A command that only names sudo, such as `grep sudo auth.log`, is
    /// not primed, because failed sudo validation would keep it from running.
    public static func mentionsSudo(_ command: String) -> Bool {
        command.range(of: #"(^|[;&|(`\n])[ \t]*sudo([ \t\n;&|)`]|$)"#, options: .regularExpression) != nil
    }

    var requiresIndividualApproval: Bool { touchesLocalFile || primesSudo }
}

public struct AIApprovalRequest: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var hostLabel: String
    public var operation: AIOperation
    public var presentedAt: Date
    public var expiresAt: Date

    /// False when "allow for session" must not be offered.
    public var offersSessionDecision: Bool { !operation.requiresIndividualApproval }

    public init(id: UUID = UUID(), hostLabel: String, operation: AIOperation, presentedAt: Date, expiresAt: Date) {
        self.id = id
        self.hostLabel = hostLabel
        self.operation = operation
        self.presentedAt = presentedAt
        self.expiresAt = expiresAt
    }
}

public enum AIApprovalDecision: Sendable, Equatable {
    case allowOnce
    case allowSession
    case reject
}

enum AIApprovalOutcome: Sendable, Equatable {
    case approved
    case awaiting(AIApprovalRequest)
    case rejected
    case expired
    case revoked
    case mismatch
    case busy
    case tooManyPending
    case cancelled
}

/// The single place that decides whether an operation may run.
///
/// Every state change happens in one synchronous step of this actor, so an approval is claimed
/// and consumed without a window in which a second caller could take it. Each pending request
/// has one deadline, started when the card is created, and one waiter at most.
actor AIApprovalBroker {
    static let maxPending = 32
    static let maxPendingPerSession = 8
    static let maxGrants = 1024

    private enum Wake: Sendable {
        case decided(AIApprovalDecision)
        case expired
        case revoked
        case cancelled
    }

    private struct Waiter {
        var token: UUID
        var continuation: CheckedContinuation<Wake, Never>
    }

    private struct Entry {
        var request: AIApprovalRequest
        var revision: UInt64
        var deadline: Duration
        var decision: AIApprovalDecision?
        var claimed = false
        var waiter: Waiter?
        var timer: Task<Void, Never>?
    }

    private struct Grant {
        var hostID: UUID
        var revision: UInt64
        var sequence: Int
    }

    private let gate: any AIApprovalGate
    private let clock: any AIClock
    private let timeout: Duration
    private var entries: [UUID: Entry] = [:]
    private var presentations: [UUID: Task<Void, Never>] = [:]
    private var byOperation: [AIOperation: UUID] = [:]
    private var grants: [UUID: Grant] = [:]
    private var grantSequence = 0
    private var closed = false
    private(set) var generation: UInt64 = 0
    nonisolated let publicationGate = AIPublicationGate()

    init(gate: any AIApprovalGate, clock: any AIClock, timeout: Duration) {
        self.gate = gate
        self.clock = clock
        self.timeout = timeout
    }

    var pendingCount: Int { entries.count }
    var grantCount: Int { grants.count }
    var claimedCount: Int { entries.values.filter(\.claimed).count }

    func recordedDecision(for id: UUID) -> AIApprovalDecision? { entries[id]?.decision }

    func authorize(
        _ operation: AIOperation, policy: AICommandPolicy, revision: UInt64,
        hostLabel: String, approvalID: UUID?, generation: UInt64,
        autoRunPrimesSudo: Bool = false, autoRunTransfersLocalFiles: Bool = false
    ) async -> AIApprovalOutcome {
        guard !Task.isCancelled,
              publicationGate.allows(generation: generation, scope: operation.publicationScope) else { return .revoked }
        if let approvalID {
            guard let entry = entries[approvalID], entry.request.operation == operation else { return .mismatch }
            guard entry.revision == revision else {
                discard(approvalID, wake: .revoked)
                return .revoked
            }
            return await follow(approvalID)
        }
        if policy == .autoRun,
           !operation.touchesLocalFile || autoRunTransfersLocalFiles,
           !operation.primesSudo || autoRunPrimesSudo {
            return .approved
        }
        if !operation.requiresIndividualApproval,
           let grant = grants[operation.sessionID], grant.revision == revision {
            return .approved
        }
        var existing = byOperation[operation]
        if let id = existing, entries[id]?.revision != revision {
            discard(id, wake: .revoked)
            existing = nil
        }
        if let id = existing { return await follow(id) }
        return present(operation, revision: revision, hostLabel: hostLabel)
    }

    func revoke(hostID: UUID) {
        generation &+= 1
        publicationGate.invalidate(generation: generation, hostID: hostID, closed: closed)
        for (id, entry) in entries where entry.request.operation.hostID == hostID {
            discard(id, wake: .revoked)
        }
        grants = grants.filter { $0.value.hostID != hostID }
    }

    func revoke(sessionID: UUID) {
        generation &+= 1
        publicationGate.invalidate(generation: generation, sessionID: sessionID, closed: closed)
        for (id, entry) in entries where entry.request.operation.sessionID == sessionID {
            discard(id, wake: .revoked)
        }
        grants[sessionID] = nil
    }

    func shutdown() async {
        closed = true
        publicationGate.invalidate(generation: generation, closed: true)
        let activePresentations = Array(presentations.values)
        for id in Array(entries.keys) { discard(id, wake: .revoked) }
        grants.removeAll()
        for task in activePresentations { await task.value }
    }

    private func present(_ operation: AIOperation, revision: UInt64, hostLabel: String) -> AIApprovalOutcome {
        let pendingForSession = entries.values.filter {
            $0.request.operation.sessionID == operation.sessionID
        }.count
        guard entries.count < Self.maxPending, presentations.count < Self.maxPending,
              pendingForSession < Self.maxPendingPerSession else {
            return .tooManyPending
        }
        let deadline = clock.monotonicTime() + timeout
        let now = clock.now()
        let seconds = Double(timeout.components.seconds)
            + Double(timeout.components.attoseconds) / 1e18
        let request = AIApprovalRequest(
            hostLabel: hostLabel, operation: operation,
            presentedAt: now, expiresAt: now.addingTimeInterval(seconds))
        let id = request.id
        var entry = Entry(request: request, revision: revision, deadline: deadline)
        presentations[id] = Task { [weak self, gate] in
            let decision = Task.isCancelled ? nil : await gate.present(request)
            await self?.finishPresentation(id, decision: decision)
        }
        entry.timer = Task { [weak self, clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            await self?.expire(id)
        }
        entries[id] = entry
        byOperation[operation] = id
        return .awaiting(request)
    }

    private func follow(_ id: UUID) async -> AIApprovalOutcome {
        guard let entry = entries[id] else { return .revoked }
        guard clock.monotonicTime() < entry.deadline else {
            expire(id)
            return .expired
        }
        guard !entry.claimed else { return .busy }
        if let decision = entry.decision {
            consume(id, decision)
            return Self.outcome(of: decision)
        }
        entries[id]?.claimed = true
        switch await wait(for: id) {
        case .decided(let decision): return Self.outcome(of: decision)
        case .expired: return .expired
        case .revoked: return .revoked
        case .cancelled: return .cancelled
        }
    }

    private func wait(for id: UUID) async -> Wake {
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Wake, Never>) in
                entries[id]?.waiter = Waiter(token: token, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, token: token) }
        }
    }

    private func cancelWaiter(_ id: UUID, token: UUID) {
        guard let waiter = entries[id]?.waiter, waiter.token == token else { return }
        entries[id]?.waiter = nil
        entries[id]?.claimed = false
        waiter.continuation.resume(returning: .cancelled)
    }

    private func finishPresentation(_ id: UUID, decision: AIApprovalDecision?) {
        if let decision { decided(id, decision) }
        presentations.removeValue(forKey: id)
    }

    private func decided(_ id: UUID, _ decision: AIApprovalDecision) {
        guard let entry = entries[id], entry.decision == nil else { return }
        guard clock.monotonicTime() < entry.deadline else {
            expire(id)
            return
        }
        if let waiter = entry.waiter {
            consume(id, decision)
            waiter.continuation.resume(returning: .decided(decision))
        } else {
            entries[id]?.decision = decision
        }
    }

    private func expire(_ id: UUID) { discard(id, wake: .expired) }

    private func consume(_ id: UUID, _ decision: AIApprovalDecision) {
        guard let entry = entries[id] else { return }
        let operation = entry.request.operation
        remove(id)
        guard decision == .allowSession, !operation.touchesLocalFile else { return }
        if grants.count >= Self.maxGrants, grants[operation.sessionID] == nil,
           let oldest = grants.min(by: { $0.value.sequence < $1.value.sequence })?.key {
            grants[oldest] = nil
        }
        grantSequence += 1
        grants[operation.sessionID] = Grant(
            hostID: operation.hostID, revision: entry.revision, sequence: grantSequence)
    }

    private func discard(_ id: UUID, wake: Wake) {
        guard let entry = entries[id] else { return }
        remove(id)
        entry.waiter?.continuation.resume(returning: wake)
    }

    private func remove(_ id: UUID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        byOperation[entry.request.operation] = nil
        entry.timer?.cancel()
        presentations[id]?.cancel()
    }

    private static func outcome(of decision: AIApprovalDecision) -> AIApprovalOutcome {
        decision == .reject ? .rejected : .approved
    }
}
