import Foundation
import Observation
import TermosDesign
import TermosSession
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
        library.pinnedHosts
    }

    /// Hosts connected most recently. Before any connection, the newest hosts.
    public var recentHosts: [HostSnapshot] {
        let connected = library.hosts
            .filter { $0.lastConnectedAt != nil && !$0.isPinned }
            .sorted { ($0.lastConnectedAt ?? .distantPast) > ($1.lastConnectedAt ?? .distantPast) }
        if !connected.isEmpty { return Array(connected.prefix(Self.recentLimit)) }
        return Array(library.hosts.filter { !$0.isPinned }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(Self.recentLimit))
    }

    public var hasConnectionHistory: Bool { library.hosts.contains { $0.lastConnectedAt != nil } }

    /// Open sessions of every window.
    public var sessions: [SessionHandle] { environment.sessions.handles }
    public var transfers: [TransferItem] { environment.transfers.items }
    public var agentSessions: [AIWatchSession] { environment.aiAccess.sessions.sessions }
    public var forwards: [ForwardSnapshot] { library.forwards }

    /// Up to three host colors for the light across the top of home.
    public var ambientColors: [HostColor] {
        let sessionHosts = sessions.compactMap { library.host($0.hostID) }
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

/// What a host card or row says about the sessions open to it, the user's and the agents'.
@MainActor
struct HostStatus: Equatable {
    let status: ConnectionStatus
    let text: String

    init(host: UUID, environment: AppEnvironment, localizer l: Localizer) {
        let own = environment.sessions.handles.filter { $0.hostID == host }
            .map { SessionStatusText($0.session.state, localizer: l, now: .now).status }
        let agents = environment.aiAccess.sessions.sessions.filter { $0.hostID == host }
            .map { AIPresentation.status($0.state) }
        let open = own + agents
        status = [ConnectionStatus.connected, .connecting, .failed].first { open.contains($0) } ?? .idle
        text = switch status {
        case .connected: l(.sessionStatusLive)
        case .connecting: l(.sessionStatusConnecting)
        case .failed: l(.sessionStatusFailed)
        case .idle: l(.statusIdle)
        }
    }
}

/// The host list of one folder, or of all hosts: search, sort and layout.
@MainActor
@Observable
public final class HostsViewModel {
    /// The hosts of one section of a folder, or of no section, as the list shows them.
    public struct HostGroup: Identifiable, Sendable {
        /// Nil for the hosts without a section, which are shown first and without a heading.
        public let section: FolderSectionSnapshot?
        /// Empty while the section is collapsed.
        public let hosts: [HostSnapshot]
        /// The hosts of the section, those that match while searching.
        public let count: Int
        public let isCollapsed: Bool

        public var id: UUID? { section?.id }
    }

    public let folderID: UUID?
    public var searchText = ""
    /// The section whose title is being edited in place.
    public var renamingSection: UUID?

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
        let matched = HostSearch.matches(searchText, in: members, username: \.username)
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
        sortOrder == .manual && !isSearching
    }

    public var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The sections of the folder; empty for all hosts, which are never shown in sections.
    public var sections: [FolderSectionSnapshot] {
        folderID == nil ? [] : folder?.sections ?? []
    }

    public var showsSections: Bool { !sections.isEmpty }

    /// The visible hosts by section: hosts without a section first, then each section in order.
    /// A search hides sections without a match and shows the matches of collapsed sections.
    public var groups: [HostGroup] {
        let sections = sections
        let visible = visibleHosts
        let known = Set(sections.map(\.id))
        let searching = isSearching
        var result: [HostGroup] = []
        let loose = visible.filter { $0.sectionID.map { !known.contains($0) } ?? true }
        if !loose.isEmpty {
            result.append(HostGroup(section: nil, hosts: loose, count: loose.count, isCollapsed: false))
        }
        for section in sections {
            let hosts = visible.filter { $0.sectionID == section.id }
            if searching && hosts.isEmpty { continue }
            let collapsed = section.isCollapsed && !searching
            result.append(HostGroup(section: section, hosts: collapsed ? [] : hosts, count: hosts.count, isCollapsed: collapsed))
        }
        return result
    }

    /// Adds a section titled `title` at the end of the folder and starts editing its title.
    public func newSection(title: String, actions: LibraryActions) async {
        guard let folderID, let section = await actions.createSection(in: folderID, title: title) else { return }
        renamingSection = section.id
    }

    /// Saves a non-empty title and ends editing. An empty title keeps the previous one.
    public func finishRenaming(_ id: UUID, title: String, actions: LibraryActions) async {
        if renamingSection == id { renamingSection = nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await actions.renameSection(id, title: trimmed)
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

/// The keys and the saved passwords without a host in security settings.
@MainActor
@Observable
public final class KeysViewModel {
    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var keys: [KeySnapshot] { environment.library.keys }
    public var savedPasswords: [SavedPasswordSnapshot] { environment.library.savedPasswords }

    public func hosts(using key: UUID) -> [HostSnapshot] {
        environment.library.hosts(using: key)
    }

    public var secretStatus: SecretStorageStatus { environment.secretStatus }

    public var passwordCount: Int {
        environment.library.hosts.filter(\.hasPassword).count + savedPasswords.filter(\.hasSecret).count
    }
    public var keyCount: Int { keys.filter(\.hasPrivateKey).count }
    public var passphraseCount: Int { keys.filter(\.hasPassphrase).count }
}
