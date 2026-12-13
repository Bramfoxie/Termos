import Foundation
import TermosAI
import TermosSession
import TermosSSH
import TermosStore

/// Port forwards of agent-visible hosts on the app's forward engine.
///
/// A forward the agent creates starts disabled. Enabling one on a host whose commands need
/// confirmation asks the user first. The forward then connects with the user's host key
/// rules: a changed key disables it again and fails the call before any credential is sent,
/// and an unknown key waits for the user in the forwards list.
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
        engine.sync((try? await Self.read(hosts: hosts, forwards: forwards).forwards) ?? [])
        changed()
        recorder.record(.deleteForward, from: mark, hostID: deleted.hostID, hostLabel: deleted.hostLabel,
                        detail: deleted.name, result: .succeeded)
        return true
    }

    public func setForwardEnabled(id: UUID, enabled: Bool) async throws(AIServiceFailure) -> AIForward? {
        let mark = recorder.start()
        let action: AIActivityEntry.Action = enabled ? .enableForward : .disableForward
        guard let (host, forward) = try await visibleForward(id), let described = describe(forward) else { return nil }
        if enabled, !forward.enabled, AIPolicy.commandPolicy(host, defaults: defaults) == .confirmEach {
            let approval = AIForwardApproval(
                forwardID: id, name: forward.name, direction: described.direction, rules: described.rules)
            guard await approvals.approveForward(approval, hostID: host.id, hostLabel: host.label) else {
                recorder.record(action, from: mark, hostID: host.id, hostLabel: host.label, detail: Self.summary(described),
                                result: .rejected)
                throw .unavailable
            }
        }
        let updated: ForwardSnapshot?
        do {
            updated = try await Self.setEnabled(enabled, id: id, hosts: hosts, forwards: forwards)
        } catch {
            throw .unavailable
        }
        guard let updated else { return nil }
        engine.intentChanged(updated)
        changed()
        if enabled {
            do throws(AIServiceFailure) {
                try await settle(id)
            } catch {
                _ = try? await forwards.setEnabled(false, for: id)
                engine.stop(id)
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

    /// Waits until the forward listens, fails, or waits for the user. A changed host key
    /// fails the call; the engine is stopped by the caller.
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
            case .active, .failed, .inactive, .reconnecting:
                if case .failed(.connection(let failure)) = engine.state(of: id),
                   AISessionRegistry.category(failure) == .hostKeyRejected {
                    throw .hostKeyRejected
                }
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
    private static func setEnabled(
        _ enabled: Bool, id: UUID, hosts: any HostRepository, forwards: any ForwardRepository
    ) throws -> ForwardSnapshot? {
        guard try visible(id, hosts: hosts, forwards: forwards) != nil else { return nil }
        return try forwards.setEnabled(enabled, for: id)
    }
}
