import Foundation
import Observation
import TermosDesign
import TermosStore

/// What home shows: pinned and recent hosts, and the side panels.
@MainActor
@Observable
public final class HomeViewModel {
    public static let recentLimit = 6

    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    private var library: Library { environment.library }

    public var isFirstLaunch: Bool { library.isLoaded && library.hosts.isEmpty }

    public var pinnedHosts: [HostSnapshot] {
        environment.decorations.pinnedHosts.compactMap { library.host($0) }
    }

    /// Hosts connected most recently. Before any connection, the newest hosts.
    public var recentHosts: [HostSnapshot] {
        let pinned = Set(environment.decorations.pinnedHosts)
        let connected = library.hosts
            .filter { $0.lastConnectedAt != nil && !pinned.contains($0.id) }
            .sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
        if !connected.isEmpty { return Array(connected.prefix(Self.recentLimit)) }
        return Array(library.hosts.filter { !pinned.contains($0.id) }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(Self.recentLimit))
    }

    public var hasConnectionHistory: Bool { library.hosts.contains { $0.lastConnectedAt != nil } }

    public var liveSessions: [LiveSessionSummary] { environment.sessions.liveSessions }
    public var transfers: [TransferSummary] { environment.transfers.transfers }
    public var agents: [ConnectedAgent] { environment.aiAccess.agents }
    public var forwards: [ForwardSnapshot] { library.forwards }

    /// Up to three host colors for the light across the top of home.
    public var ambientColors: [HostColor] {
        let sessionHosts = liveSessions.compactMap { library.host($0.hostID) }
        let source = sessionHosts.isEmpty ? pinnedHosts + recentHosts : sessionHosts
        var colors: [HostColor] = []
        for host in source {
            let color = Presentation.color(tint: host.tint, id: host.id)
            if !colors.contains(color) { colors.append(color) }
            if colors.count == 3 { break }
        }
        return colors.isEmpty ? [.coral, .violet, .teal] : colors
    }
}

/// The host list of one folder, or of all hosts: search, sort and layout.
@MainActor
@Observable
public final class HostsViewModel {
    public let folderID: UUID?
    public var searchText = ""

    @ObservationIgnored let environment: AppEnvironment

    public init(folder: UUID?, environment: AppEnvironment) {
        folderID = folder
        self.environment = environment
    }

    public var sortOrder: HostSortOrder {
        get { environment.settings.hostSort }
        set { environment.settings.hostSort = newValue }
    }

    public var folder: FolderSnapshot? { environment.library.folder(folderID) }

    /// The hosts of the folder in manual order, before search and sort.
    public var members: [HostSnapshot] { environment.library.hosts(in: folderID) }

    public var visibleHosts: [HostSnapshot] {
        let library = environment.library
        let matched = HostSearch.matches(searchText, in: members, username: library.username(for:))
        let searching = !searchText.trimmingCharacters(in: .whitespaces).isEmpty
        switch sortOrder {
        case .manual:
            return searching ? matched : members
        case .name:
            return matched.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        case .address:
            return matched.sorted { $0.hostname.localizedStandardCompare($1.hostname) == .orderedAscending }
        case .lastConnected:
            return matched.sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
        }
    }

    /// Manual reordering is offered only in manual order without a search.
    public var canReorder: Bool {
        sortOrder == .manual && searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

/// The forward list: a kind filter over forwards grouped by folder.
@MainActor
@Observable
public final class ForwardsViewModel {
    public enum Filter: String, CaseIterable, Sendable, Identifiable {
        case all, local, remote, dynamic
        public var id: String { rawValue }

        var kind: ForwardKind? {
            switch self {
            case .all: nil
            case .local: .local
            case .remote: .remote
            case .dynamic: .dynamic
            }
        }
    }

    public struct Section: Identifiable {
        public var id: UUID?
        public var folder: FolderSnapshot?
        public var forwards: [ForwardSnapshot]
    }

    public var filter: Filter = .all

    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var filtered: [ForwardSnapshot] {
        environment.library.forwards.filter { filter.kind == nil || $0.kind == filter.kind }
    }

    public func count(_ filter: Filter) -> Int {
        environment.library.forwards.filter { filter.kind == nil || $0.kind == filter.kind }.count
    }

    /// Forwards without a folder first, then one section per folder in folder order.
    /// Empty folders are kept so forwards can be dropped into them.
    public var sections: [Section] {
        let forwards = filtered
        var result: [Section] = []
        let loose = forwards.filter { $0.folderID == nil }
        if !loose.isEmpty { result.append(Section(id: nil, folder: nil, forwards: loose)) }
        for folder in environment.library.forwardFolders {
            result.append(Section(id: folder.id, folder: folder, forwards: forwards.filter { $0.folderID == folder.id }))
        }
        return result
    }

    public var enabledCount: Int { environment.library.forwards.filter(\.enabled).count }
}

/// The identity list in security settings.
@MainActor
@Observable
public final class IdentitiesViewModel {
    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var identities: [IdentitySnapshot] { environment.library.identities }

    public func hosts(using identity: UUID) -> [HostSnapshot] {
        environment.library.hosts(using: identity)
    }

    public var secretStatus: SecretStorageStatus { environment.secretStatus }

    public var passwordCount: Int { identities.filter { $0.kind == .password && $0.hasSecret }.count }
    public var keyCount: Int { identities.filter { $0.kind == .key && $0.hasSecret }.count }
    public var passphraseCount: Int { identities.filter(\.hasPassphrase).count }
}

/// The token and server controls of the AI access settings.
@MainActor
@Observable
public final class AIAccessSettingsModel {
    public enum TokenState: Equatable, Sendable {
        case unknown
        case loaded(String)
        case unavailable
    }

    public private(set) var token: TokenState = .unknown
    public var isTokenShown = false

    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var settings: AppSettings { environment.settings }
    public var serverState: AIServerState { environment.aiAccess.serverState }

    public func loadToken() {
        do {
            token = .loaded(try environment.aiTokens.token())
        } catch {
            token = .unavailable
        }
    }

    public func regenerateToken() async {
        do {
            token = .loaded(try environment.aiTokens.regenerate())
            await environment.aiAccess.configurationChanged(enabled: settings.aiEnabled, port: settings.aiPort)
        } catch {
            token = .unavailable
        }
    }

    public func copyToken() {
        guard case .loaded(let value) = token else { return }
        environment.clipboard.copy(value)
    }

    public func applyConfiguration() async {
        await environment.aiAccess.configurationChanged(enabled: settings.aiEnabled, port: settings.aiPort)
    }

    /// The JSON an MCP client needs to reach the local server.
    public var clientConfiguration: String? {
        guard case .loaded(let value) = token else { return nil }
        return """
        {"mcpServers":{"termos":{"type":"http","url":"http://127.0.0.1:\(settings.aiPort)/mcp","headers":{"Authorization":"Bearer \(value)"}}}}
        """
    }
}
