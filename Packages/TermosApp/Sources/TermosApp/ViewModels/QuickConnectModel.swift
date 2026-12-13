import Foundation
import Observation
import TermosStore

/// The quick connect field: host search plus a typed address that can be connected or saved.
@MainActor
@Observable
public final class QuickConnectModel {
    public enum Suggestion: Hashable, Sendable, Identifiable {
        case host(UUID)
        case connect(QuickConnectAddress)
        case save(QuickConnectAddress)

        public var id: String {
            switch self {
            case .host(let id): "host:\(id)"
            case .connect(let address): "connect:\(address.displayString)"
            case .save(let address): "save:\(address.displayString)"
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case connect(SessionTarget)
        case saveAsHost(QuickConnectAddress)
    }

    public static let hostLimit = 5

    public var text = "" {
        didSet { if text != oldValue { highlighted = 0 } }
    }
    public var highlighted = 0

    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var isActive: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty }

    public var address: QuickConnectAddress? { QuickConnectAddress.parse(text) }

    public var matchingHosts: [HostSnapshot] {
        guard isActive else { return [] }
        let library = environment.library
        return Array(HostSearch.matches(text, in: library.hosts, username: library.username(for:)).prefix(Self.hostLimit))
    }

    /// Matching hosts first, then connect and save entries for a typed address that is not
    /// exactly a saved host.
    public var suggestions: [Suggestion] {
        let hosts = matchingHosts
        var result = hosts.map { Suggestion.host($0.id) }
        if let address {
            let library = environment.library
            let exact = hosts.contains { host in
                host.hostname == address.host
                    && (address.port ?? StoreValidation.defaultSSHPort) == host.port
                    && (address.user == nil || address.user == library.username(for: host))
            }
            if !exact {
                result.append(.connect(address))
                result.append(.save(address))
            }
        }
        return result
    }

    public func moveHighlight(by offset: Int) {
        let count = suggestions.count
        guard count > 0 else { return }
        highlighted = (highlighted + offset + count) % count
    }

    /// The action for the highlighted suggestion, or for `suggestion` when given.
    public func action(for suggestion: Suggestion? = nil) -> Action? {
        let list = suggestions
        guard let chosen = suggestion ?? (list.indices.contains(highlighted) ? list[highlighted] : nil) else { return nil }
        switch chosen {
        case .host(let id): return .connect(.host(id))
        case .connect(let address): return .connect(.address(address))
        case .save(let address): return .saveAsHost(address)
        }
    }

    public func reset() {
        text = ""
        highlighted = 0
    }
}
