import Foundation
import Observation
import TermosDesign

/// What an agent may do on a host without asking, when the host is visible to agents.
public enum HostAIPolicy: String, CaseIterable, Sendable, Codable, Identifiable {
    /// Use the default from the AI access settings.
    case followDefault
    case confirmEach
    case autoRun

    public var id: String { rawValue }
}

/// Host and folder attributes that TermosStore has no fields for: host symbol, pin state
/// and agent policy, folder color.
///
/// They live in the settings suite, keyed by record id, until the store schema carries them.
/// Entries for deleted records are dropped by `prune(keeping:)`.
@MainActor
@Observable
public final class RecordDecorations {
    struct Payload: Codable, Equatable {
        var hostSymbols: [UUID: String] = [:]
        var pinnedHosts: [UUID] = []
        var hostAIPolicies: [UUID: HostAIPolicy] = [:]
        var folderColors: [UUID: HostColor] = [:]
    }

    static let key = "termos.records.decorations"

    @ObservationIgnored private let defaults: UserDefaults
    private var payload: Payload {
        didSet {
            guard payload != oldValue, let data = try? JSONEncoder().encode(payload) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key), let decoded = try? JSONDecoder().decode(Payload.self, from: data) {
            payload = decoded
        } else {
            payload = Payload()
        }
    }

    public func symbol(forHost id: UUID) -> HostSymbol? {
        payload.hostSymbols[id].map(HostSymbolCoding.decode)
    }

    public func setSymbol(_ symbol: HostSymbol?, forHost id: UUID) {
        payload.hostSymbols[id] = symbol.map(HostSymbolCoding.encode)
    }

    public var pinnedHosts: [UUID] { payload.pinnedHosts }

    public func isPinned(_ id: UUID) -> Bool { payload.pinnedHosts.contains(id) }

    public func setPinned(_ pinned: Bool, host id: UUID) {
        if pinned {
            guard !payload.pinnedHosts.contains(id) else { return }
            payload.pinnedHosts.append(id)
        } else {
            payload.pinnedHosts.removeAll { $0 == id }
        }
    }

    /// Moves `id` to the position of `target` in the pinned order.
    public func movePinned(_ id: UUID, before target: UUID) {
        var order = payload.pinnedHosts
        guard id != target, let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        let to = order.firstIndex(of: target) ?? order.endIndex
        order.insert(id, at: to)
        payload.pinnedHosts = order
    }

    public func aiPolicy(forHost id: UUID) -> HostAIPolicy {
        payload.hostAIPolicies[id] ?? .followDefault
    }

    public func setAIPolicy(_ policy: HostAIPolicy, forHost id: UUID) {
        payload.hostAIPolicies[id] = policy == .followDefault ? nil : policy
    }

    public func color(forFolder id: UUID) -> HostColor? { payload.folderColors[id] }

    public func setColor(_ color: HostColor?, forFolder id: UUID) {
        payload.folderColors[id] = color
    }

    /// Copies the host attributes of `source` to `copy`, for duplicated hosts.
    public func copyHostAttributes(from source: UUID, to copy: UUID) {
        var next = payload
        next.hostSymbols[copy] = next.hostSymbols[source]
        next.hostAIPolicies[copy] = next.hostAIPolicies[source]
        payload = next
    }

    /// Drops entries whose record no longer exists.
    public func prune(hosts: Set<UUID>, folders: Set<UUID>) {
        var next = payload
        next.hostSymbols = next.hostSymbols.filter { hosts.contains($0.key) }
        next.pinnedHosts = next.pinnedHosts.filter { hosts.contains($0) }
        next.hostAIPolicies = next.hostAIPolicies.filter { hosts.contains($0.key) }
        next.folderColors = next.folderColors.filter { folders.contains($0.key) }
        payload = next
    }
}

/// The string form of a host symbol: an SF Symbol name, or `os:` and an OS glyph name.
enum HostSymbolCoding {
    static func encode(_ symbol: HostSymbol) -> String {
        switch symbol {
        case .system(let name): name
        case .os(let glyph): "os:" + glyph.rawValue
        }
    }

    static func decode(_ string: String) -> HostSymbol {
        if string.hasPrefix("os:"), let glyph = OSGlyph(rawValue: String(string.dropFirst(3))) {
            return .os(glyph)
        }
        return .system(string)
    }
}
