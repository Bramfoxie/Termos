import Foundation
import TermosAI
import TermosSession
import TermosSSH
import TermosStore

/// Port forwards of agent-visible hosts on the app's forward engine.
///
/// A forward the agent creates starts disabled. An enable call that would start a listener on
/// a host whose commands need confirmation asks the user first, whatever the stored flag says.
/// The forward then connects with the user's host key rules: a changed key disables it again
/// and fails the call before any credential is sent, and an unknown key waits for the user in
/// the forwards list. A forward the agent started is stopped and disabled when its host's
/// route, endpoints or visibility change, when its host starts to need confirmation, and when
/// AI access turns off.
@MainActor
public final class AIForwardService: AIForwardDirectory {
    private let forwards: any ForwardRepository
    private let hosts: any HostRepository
    private let engine: ForwardEngine
    private let approvals: AIApprovalCenter
    private let defaults: AIPolicyDefaults
    private let recorder: AIActivityRecorder
    private let settleTimeout: Duration
    private let changed: @MainActor () -> Void
    /// Forwards whose listener an agent started, with what it was started under.
    private var started: [UUID: Started] = [:]

    /// The parts of a forward and its host that an agent's start depends on.
    struct Started: Equatable {
        var kind: ForwardKind
        var rules: [ForwardRule]
        var hostID: UUID
        var pin: AIRoutePin
        var policy: AICommandPolicy

        init?(forward: ForwardSnapshot, host: HostSnapshot, pin: AIRoutePin?, defaults: AIPolicyDefaults) {
            guard let pin, host.id == forward.hostID, host.aiVisible, !forward.rulesCorrupt else { return nil }
            kind = forward.kind
            rules = forward.rules
            hostID = forward.hostID
            self.pin = pin
            policy = AIPolicy.commandPolicy(host, defaults: defaults)
        }
    }

    public init(
        forwards: any ForwardRepository, hosts: any HostRepository, engine: ForwardEngine, approvals: AIApprovalCenter,
        defaults: AIPolicyDefaults, recorder: AIActivityRecorder, settleTimeout: Duration = .seconds(15),
        changed: @escaping @MainActor () -> Void
    ) {
        self.forwards = forwards
        self.hosts = hosts
        self.engine = engine
        self.approvals = approvals
        self.defaults = defaults
        self.recorder = recorder
        self.settleTimeout = settleTimeout
        self.changed = changed
    }

    public func listForwards() async throws(AIServiceFailure) -> [AIForward] {
        let snapshot: (hosts: [HostSnapshot], forwards: [ForwardSnapshot])
        do {
            snapshot = try await Self.read(hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
        let visible = Set(snapshot.hosts.filter(\.aiVisible).map(\.id))
        return snapshot.forwards.filter { visible.contains($0.hostID) }.compactMap(describe)
    }

    public func createForward(_ draft: AINewForward) async throws(AIServiceFailure) -> AICreateForwardOutcome {
        let mark = recorder.start()
        let rules = try Self.rules(draft)
        let kind: ForwardKind = draft.direction == .localToRemote ? .local : .remote
        let created: ForwardSnapshot?
        do {
            created = try await Self.create(draft, kind: kind, rules: rules, hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
        guard let created, let forward = describe(created) else {
            recorder.record(.createForward, from: mark, hostID: draft.hostID, hostLabel: "", result: .notFound)
            return .hostNotFound
        }
        changed()
        recorder.record(.createForward, from: mark, hostID: created.hostID, hostLabel: created.hostLabel,
                        detail: Self.summary(forward), result: .succeeded)
        return .created(forward)
    }

    public func deleteForward(id: UUID) async throws(AIServiceFailure) -> Bool {
        let mark = recorder.start()
        let deleted: ForwardSnapshot?
        do {
            deleted = try await Self.delete(id, hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
        guard let deleted else { return false }
        engine.stop(id)
        let intents = engine.intentMark
        if let current = try? await Self.read(hosts: hosts, forwards: forwards).forwards {
            engine.sync(current, asOf: intents)
        }
        changed()
        recorder.record(.deleteForward, from: mark, hostID: deleted.hostID, hostLabel: deleted.hostLabel,
                        detail: deleted.name, result: .succeeded)
        return true
    }

    public func setForwardEnabled(id: UUID, enabled: Bool) async throws(AIServiceFailure) -> AIForward? {
        let mark = recorder.start()
        let action: AIActivityEntry.Action = enabled ? .enableForward : .disableForward
        let read: (host: HostSnapshot, forward: ForwardSnapshot, pin: AIRoutePin?)?
        do {
            read = try await Self.visibleWithRoute(id, hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
        guard let read, let described = describe(read.forward) else { return nil }
        let (host, forward) = (read.host, read.forward)
        guard enabled else {
            let updated: ForwardSnapshot?
            do {
                updated = try await Self.setEnabled(false, id: id, hosts: hosts, forwards: forwards)
            } catch {
                throw .unavailable
            }
            guard let updated else { return nil }
            started[id] = nil
            engine.intentChanged(updated)
            changed()
            recorder.record(action, from: mark, hostID: host.id, hostLabel: host.label, detail: Self.summary(described),
                            result: .succeeded)
            return describe(updated)
        }
        // A route through a host hidden from agents is refused like a hidden forward.
        guard let expected = Started(forward: forward, host: host, pin: read.pin, defaults: defaults) else { return nil }
        let startsListener = !forward.enabled || !engine.state(of: id).isRunning
        if startsListener, expected.policy == .confirmEach {
            let approval = AIForwardApproval(
                forwardID: id, name: forward.name, direction: described.direction, rules: described.rules,
                exposedAddresses: Self.exposedAddresses(forward))
            guard await approvals.approveForward(approval, hostID: host.id, hostLabel: host.label) else {
                recorder.record(action, from: mark, hostID: host.id, hostLabel: host.label, detail: Self.summary(described),
                                result: .rejected)
                throw .unavailable
            }
        }
        let updated: ForwardSnapshot?
        do {
            updated = try await Self.enable(id, expecting: expected, defaults: defaults, hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
        guard let updated else {
            // The forward, its host or its route changed while the card was open.
            recorder.record(action, from: mark, hostID: host.id, hostLabel: host.label, detail: Self.summary(described),
                            result: .stale)
            throw .unavailable
        }
        if startsListener { started[id] = expected }
        engine.intentChanged(updated)
        changed()
        if startsListener {
            do throws(AIServiceFailure) {
                try await settle(id)
            } catch {
                started[id] = nil
                engine.stop(id)
                _ = try? await Self.disable(id, ifStill: expected, hosts: hosts, forwards: forwards)
                changed()
                recorder.record(action, from: mark, hostID: host.id, hostLabel: host.label, detail: Self.summary(described),
                                result: .failed(error))
                throw error
            }
        }
        recorder.record(action, from: mark, hostID: host.id, hostLabel: host.label, detail: Self.summary(described),
                        result: .succeeded)
        return describe(updated)
    }

    /// Stops and disables the forwards an agent started whose host or route no longer match
    /// their start, or whose policy became stricter. Forgets those that were turned off or
    /// deleted by other means; one that only waits to run again stays tracked.
    func refresh(hosts snapshot: [HostSnapshot]) {
        let byID = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, expected) in started {
            if !engine.state(of: id).isRunning { forgetIfTurnedOff(id, expected) }
            let host = byID[expected.hostID]
            let current = host.map { (pin: AIRoutePin.make($0.id, in: snapshot), host: $0) }
            if let current, current.pin == expected.pin, current.host.aiVisible {
                // A looser policy takes nothing back from a start that was allowed before.
                let policy = AIPolicy.commandPolicy(current.host, defaults: defaults)
                if policy == expected.policy || policy == .autoRun { continue }
            }
            revoke(id, expected)
        }
    }

    /// Stops and disables every forward an agent started, for AI access turning off.
    func revokeAll() {
        for (id, expected) in started { revoke(id, expected) }
    }

    private func forgetIfTurnedOff(_ id: UUID, _ expected: Started) {
        Task { @MainActor in
            guard await !Self.isEnabled(id, forwards: forwards) else { return }
            if started[id] == expected, !engine.state(of: id).isRunning { started[id] = nil }
        }
    }

    private func revoke(_ id: UUID, _ expected: Started) {
        started[id] = nil
        engine.stop(id)
        let hosts = hosts
        let forwards = forwards
        let changed = changed
        Task { @MainActor in
            _ = try? await Self.disable(id, ifStill: expected, hosts: hosts, forwards: forwards)
            changed()
        }
    }

    /// Waits until the forward listens, fails, or waits for the user. A listener that failed
    /// throws its reason; a forward still starting at the deadline returns, and the caller
    /// reports its state.
    private func settle(_ id: UUID) async throws(AIServiceFailure) {
        let deadline = ContinuousClock.now + settleTimeout
        // The runner reports `.starting` from its own task, so `.inactive` right after
        // `intentChanged` means it has not begun yet.
        var begun = false
        while ContinuousClock.now < deadline {
            switch engine.state(of: id) {
            case .inactive where !begun:
                guard await Self.isEnabled(id, forwards: forwards) else { return }
                do {
                    try await Task.sleep(for: .milliseconds(20))
                } catch {
                    throw .cancelled
                }
            case .failed(let failure):
                throw Self.category(failure)
            case .active, .inactive, .reconnecting:
                return
            case .waitingForUser(let prompt):
                if case .hostKeyChanged = prompt { throw .hostKeyRejected }
                return
            case .starting:
                begun = true
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    throw .cancelled
                }
            }
        }
    }

    static func category(_ failure: ForwardFailure) -> AIServiceFailure {
        switch failure {
        case .connection(let failure): AISessionRegistry.category(failure)
        case .rule(_, .localPortInUse, _, _): .unavailable
        case .rule: .remoteRejected
        case .rulesCorrupt, .noRules: .unavailable
        }
    }

    static func exposedAddresses(_ forward: ForwardSnapshot) -> [String] {
        var seen: Set<String> = []
        return forward.rules.map(\.bindAddress).filter { !ForwardEngine.isLoopback($0) && seen.insert($0).inserted }
    }

    private func visibleForward(_ id: UUID) async throws(AIServiceFailure) -> (HostSnapshot, ForwardSnapshot)? {
        do {
            return try await Self.visible(id, hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
    }

    private func describe(_ forward: ForwardSnapshot) -> AIForward? {
        let direction: AIForwardDirection
        switch forward.kind {
        case .local: direction = .localToRemote
        case .remote: direction = .remoteToLocal
        case .dynamic: return nil
        }
        return AIForward(
            id: forward.id, name: forward.name, direction: direction, hostID: forward.hostID, enabled: forward.enabled,
            status: Self.status(engine.state(of: forward.id)),
            rules: forward.rules.map {
                AIForwardRule(
                    listenPort: $0.listenPort, destHost: $0.destinationHost ?? direction.defaultDestHost,
                    destPort: $0.destinationPort ?? 0)
            })
    }

    static func status(_ state: ForwardState) -> String {
        switch state {
        case .inactive: "inactive"
        case .starting: "starting"
        case .waitingForUser: "waiting_for_user"
        case .active: "active"
        case .reconnecting: "reconnecting"
        case .failed: "failed"
        }
    }

    static func summary(_ forward: AIForward) -> String {
        let arrow = forward.direction == .localToRemote ? "L" : "R"
        return forward.rules.map { "\(arrow) \($0.listenPort) \u{2192} \($0.destHost):\($0.destPort)" }.joined(separator: ", ")
    }

    static func rules(_ draft: AINewForward) throws(AIServiceFailure) -> [ForwardRule] {
        guard !draft.rules.isEmpty, draft.rules.count <= 64 else { throw .unavailable }
        let lowestListen = draft.direction == .remoteToLocal ? 0 : 1
        return try draft.rules.map { rule throws(AIServiceFailure) in
            let host = rule.destHost.trimmingCharacters(in: .whitespaces)
            guard (lowestListen...65535).contains(rule.listenPort), (1...65535).contains(rule.destPort), !host.isEmpty,
                  !host.contains(where: { $0.isWhitespace || $0.isNewline })
            else { throw .unavailable }
            return ForwardRule(bindAddress: "127.0.0.1", listenPort: rule.listenPort, destinationHost: host,
                               destinationPort: rule.destPort)
        }
    }

    // Each step checks host visibility and acts in one turn of the store actor.

    @StoreActor
    private static func isEnabled(_ id: UUID, forwards: any ForwardRepository) -> Bool {
        (try? forwards.get(id))?.enabled ?? false
    }

    @StoreActor
    private static func read(hosts: any HostRepository, forwards: any ForwardRepository) throws
        -> (hosts: [HostSnapshot], forwards: [ForwardSnapshot]) {
        (try hosts.list(folderID: nil), try forwards.list(folderID: nil))
    }

    @StoreActor
    private static func visible(_ id: UUID, hosts: any HostRepository, forwards: any ForwardRepository) throws
        -> (HostSnapshot, ForwardSnapshot)? {
        guard let forward = try? forwards.get(id), let host = try? hosts.get(forward.hostID), host.aiVisible else {
            return nil
        }
        return (host, forward)
    }

    @StoreActor
    private static func create(
        _ draft: AINewForward, kind: ForwardKind, rules: [ForwardRule], hosts: any HostRepository,
        forwards: any ForwardRepository
    ) throws -> ForwardSnapshot? {
        guard let host = try? hosts.get(draft.hostID), host.aiVisible else { return nil }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try forwards.create(NewForward(
            name: name.isEmpty ? "\(host.label) \(rules.map { String($0.listenPort) }.joined(separator: ","))" : name,
            hostID: host.id, kind: kind, rules: rules, enabled: false))
    }

    @StoreActor
    private static func delete(_ id: UUID, hosts: any HostRepository, forwards: any ForwardRepository) throws
        -> ForwardSnapshot? {
        guard let (_, forward) = try visible(id, hosts: hosts, forwards: forwards) else { return nil }
        try forwards.delete(id)
        return forward
    }

    @StoreActor
    private static func visibleWithRoute(_ id: UUID, hosts: any HostRepository, forwards: any ForwardRepository) throws
        -> (host: HostSnapshot, forward: ForwardSnapshot, pin: AIRoutePin?)? {
        guard let (host, forward) = try visible(id, hosts: hosts, forwards: forwards) else { return nil }
        return (host, forward, AIRoutePin.current(host.id, hosts: hosts))
    }

    /// Enables the forward only while it, its host and its route are as the user approved.
    @StoreActor
    private static func enable(
        _ id: UUID, expecting expected: Started, defaults: AIPolicyDefaults, hosts: any HostRepository,
        forwards: any ForwardRepository
    ) throws -> ForwardSnapshot? {
        guard let read = try visibleWithRoute(id, hosts: hosts, forwards: forwards),
              Started(forward: read.forward, host: read.host, pin: read.pin, defaults: defaults) == expected
        else { return nil }
        return try forwards.setEnabled(true, for: id)
    }

    /// Disables the forward unless the user changed it since the agent started it.
    @StoreActor
    private static func disable(
        _ id: UUID, ifStill expected: Started, hosts: any HostRepository, forwards: any ForwardRepository
    ) throws -> ForwardSnapshot? {
        guard let forward = try? forwards.get(id), forward.enabled, forward.kind == expected.kind,
              forward.rules == expected.rules, forward.hostID == expected.hostID else { return nil }
        return try forwards.setEnabled(false, for: id)
    }

    @StoreActor
    private static func setEnabled(
        _ enabled: Bool, id: UUID, hosts: any HostRepository, forwards: any ForwardRepository
    ) throws -> ForwardSnapshot? {
        guard try visible(id, hosts: hosts, forwards: forwards) != nil else { return nil }
        return try forwards.setEnabled(enabled, for: id)
    }
}
