import Foundation
import Observation
import TermosAI

/// A forward an agent wants to start, as the user approves it.
public struct AIForwardApproval: Sendable, Equatable {
    public var forwardID: UUID
    public var name: String
    public var direction: AIForwardDirection
    public var rules: [AIForwardRule]
    /// Listen addresses other than loopback, which other machines can reach.
    public var exposedAddresses: [String]

    public init(
        forwardID: UUID, name: String, direction: AIForwardDirection, rules: [AIForwardRule],
        exposedAddresses: [String] = []
    ) {
        self.forwardID = forwardID
        self.name = name
        self.direction = direction
        self.rules = rules
        self.exposedAddresses = exposedAddresses
    }
}

/// A host an agent wants to delete, with what the deletion changes.
public struct AIHostDeletionApproval: Sendable, Equatable {
    public struct Item: Sendable, Equatable {
        public var id: UUID
        public var name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    public var hostID: UUID
    public var label: String
    public var address: String
    /// Agent-visible hosts whose route passes through the host. A deletion is refused while a
    /// hidden host depends on it, so this list is complete.
    public var dependentHosts: [Item]
    /// Forwards of the host, deleted with it.
    public var forwards: [Item]
    /// Forwards of the dependent hosts, whose route changes.
    public var dependentForwards: [Item]

    public init(
        hostID: UUID, label: String, address: String, dependentHosts: [Item] = [], forwards: [Item] = [],
        dependentForwards: [Item] = []
    ) {
        self.hostID = hostID
        self.label = label
        self.address = address
        self.dependentHosts = dependentHosts
        self.forwards = forwards
        self.dependentForwards = dependentForwards
    }
}

/// A question to the user that blocks an agent request.
public struct AIPendingApproval: Identifiable, Sendable, Equatable {
    public enum Subject: Sendable, Equatable {
        /// A command or transfer. The decision applies to this operation and no other.
        case operation(AIOperation)
        case forward(AIForwardApproval)
        case deleteHost(AIHostDeletionApproval)
    }

    public let id: UUID
    public let subject: Subject
    public let hostID: UUID
    public let hostLabel: String
    /// The agent session, for operations.
    public let sessionID: UUID?
    public let presentedAt: Date
    public let expiresAt: Date
    /// False when "allow for this session" must not be offered.
    public let offersSessionDecision: Bool
}

/// The approval cards waiting for the user, for every agent request that needs one.
///
/// A decision resolves the card with its own id only, so a card can never approve another
/// request. Cards leave the list when decided, when they expire and when the server cancels
/// them.
@MainActor
@Observable
public final class AIApprovalCenter: AIApprovalGate {
    public private(set) var pending: [AIPendingApproval] = []
    /// Called when a card appears.
    @ObservationIgnored public var onPresent: ((AIPendingApproval) -> Void)?
    /// Called when the user rejects a card.
    @ObservationIgnored public var onRejected: ((AIPendingApproval) -> Void)?

    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<AIApprovalDecision, Never>] = [:]
    @ObservationIgnored private let sleeper: any Sleeper
    @ObservationIgnored private let now: () -> Date
    /// Seconds a forward or host deletion approval stays open, as long as an operation approval.
    @ObservationIgnored let forwardTimeout: TimeInterval

    public init(sleeper: any Sleeper = TaskSleeper(), forwardTimeout: TimeInterval = 180, now: @escaping () -> Date = { Date() }) {
        self.sleeper = sleeper
        self.forwardTimeout = forwardTimeout
        self.now = now
    }

    public func present(_ request: AIApprovalRequest) async -> AIApprovalDecision {
        let card = AIPendingApproval(
            id: request.id, subject: .operation(request.operation), hostID: request.operation.hostID,
            hostLabel: request.hostLabel, sessionID: request.operation.sessionID,
            presentedAt: request.presentedAt, expiresAt: request.expiresAt,
            offersSessionDecision: request.offersSessionDecision)
        return await wait(for: card)
    }

    /// Asks before an agent starts a forward. False when the user rejects, the card expires or
    /// the caller is cancelled.
    func approveForward(_ approval: AIForwardApproval, hostID: UUID, hostLabel: String) async -> Bool {
        await approveOnce(.forward(approval), hostID: hostID, hostLabel: hostLabel)
    }

    /// Asks before an agent deletes a host. False when the user rejects, the card expires or the
    /// caller is cancelled.
    func approveHostDeletion(_ approval: AIHostDeletionApproval) async -> Bool {
        await approveOnce(.deleteHost(approval), hostID: approval.hostID, hostLabel: approval.label)
    }

    private func approveOnce(_ subject: AIPendingApproval.Subject, hostID: UUID, hostLabel: String) async -> Bool {
        let presented = now()
        let card = AIPendingApproval(
            id: UUID(), subject: subject, hostID: hostID, hostLabel: hostLabel, sessionID: nil,
            presentedAt: presented, expiresAt: presented.addingTimeInterval(forwardTimeout),
            offersSessionDecision: false)
        let timer = Task { [weak self, sleeper, forwardTimeout] in
            try? await sleeper.sleep(for: .seconds(forwardTimeout))
            guard !Task.isCancelled else { return }
            self?.dismiss(card.id)
        }
        defer { timer.cancel() }
        return await wait(for: card) == .allowOnce
    }

    /// Resolves the card `id`. A session decision on a card that does not offer one is ignored.
    public func decide(_ id: UUID, _ decision: AIApprovalDecision) {
        guard let card = pending.first(where: { $0.id == id }) else { return }
        if decision == .allowSession, !card.offersSessionDecision { return }
        finish(id, decision)
        if decision == .reject { onRejected?(card) }
    }

    public func card(_ id: UUID) -> AIPendingApproval? {
        pending.first { $0.id == id }
    }

    public func cards(forSession id: UUID) -> [AIPendingApproval] {
        pending.filter { $0.sessionID == id }
    }

    /// Rejects every open card, for example when the server stops.
    func rejectAll() {
        for card in pending { finish(card.id, .reject) }
    }

    /// Rejects the cards of a host whose agent settings changed or that was hidden.
    func reject(hostID: UUID) {
        for card in pending where card.hostID == hostID { finish(card.id, .reject) }
    }

    func reject(sessionID: UUID) {
        for card in pending where card.sessionID == sessionID { finish(card.id, .reject) }
    }

    private func wait(for card: AIPendingApproval) async -> AIApprovalDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AIApprovalDecision, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .reject)
                    return
                }
                waiters[card.id] = continuation
                pending.append(card)
                onPresent?(card)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.dismiss(card.id) }
        }
    }

    private func dismiss(_ id: UUID) {
        finish(id, .reject)
    }

    private func finish(_ id: UUID, _ decision: AIApprovalDecision) {
        pending.removeAll { $0.id == id }
        waiters.removeValue(forKey: id)?.resume(returning: decision)
    }
}
