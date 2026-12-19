import Foundation
import Observation
import Synchronization
import TermosAI
import TermosStore

/// The app-wide agent defaults, readable from the store actor and from the server's threads.
public final class AIPolicyDefaults: Sendable {
    private struct Values {
        var confirmation: AICommandConfirmation
        var showsTabs: Bool
    }

    private let values: Mutex<Values>

    public init(confirmation: AICommandConfirmation = .confirmEach, showsTabs: Bool = true) {
        values = Mutex(Values(confirmation: confirmation, showsTabs: showsTabs))
    }

    public var confirmation: AICommandConfirmation { values.withLock { $0.confirmation } }
    public var showsTabs: Bool { values.withLock { $0.showsTabs } }

    public func update(confirmation: AICommandConfirmation, showsTabs: Bool) {
        values.withLock { $0 = Values(confirmation: confirmation, showsTabs: showsTabs) }
    }
}

enum AIPolicy {
    static func commandPolicy(_ host: HostSnapshot, defaults: AIPolicyDefaults) -> AICommandPolicy {
        switch host.aiConfirmation {
        case .followDefault: defaults.confirmation == .autoRun ? .autoRun : .confirmEach
        case .alwaysConfirm: .confirmEach
        case .neverConfirm: .autoRun
        }
    }

    static func showsTab(_ host: HostSnapshot, defaults: AIPolicyDefaults) -> Bool {
        switch host.aiTab {
        case .followDefault: defaults.showsTabs
        case .on: true
        case .off: false
        }
    }
}

/// Counts changes of each host's agent visibility and command policy. A session authority
/// carries the count, so an approval or a command checked under old settings is refused.
@MainActor
@Observable
final class AIHostLedger {
    private struct Entry {
        var visible: Bool
        var policy: AICommandPolicy
        var revision: UInt64
    }

    private var entries: [UUID: Entry] = [:]
    @ObservationIgnored private var counter: UInt64 = 0

    /// The revision for the host's current settings, advancing it when they changed since
    /// the last call. Returns whether they changed.
    @discardableResult
    func observe(_ id: UUID, visible: Bool, policy: AICommandPolicy) -> (revision: UInt64, changed: Bool) {
        if let entry = entries[id], entry.visible == visible, entry.policy == policy {
            return (entry.revision, false)
        }
        let existed = entries[id] != nil
        counter &+= 1
        entries[id] = Entry(visible: visible, policy: policy, revision: counter)
        return (counter, existed)
    }

    func revision(of id: UUID) -> UInt64? {
        entries[id]?.revision
    }

    func forget(_ id: UUID) -> Bool {
        entries.removeValue(forKey: id) != nil
    }

    var knownHosts: [UUID] { Array(entries.keys) }
}
