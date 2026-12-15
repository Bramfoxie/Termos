import Foundation
import Observation
import TermosStore

/// The records of the store as the windows show them. Every window reads the same library,
/// so a change saved in one window appears in all of them after `reload()`.
@MainActor
@Observable
public final class Library {
    public private(set) var hosts: [HostSnapshot] = []
    public private(set) var hostFolders: [FolderSnapshot] = []
    public private(set) var forwardFolders: [FolderSnapshot] = []
    public private(set) var identities: [IdentitySnapshot] = []
    public private(set) var forwards: [ForwardSnapshot] = []
    public private(set) var routes: [NetworkRouteSnapshot] = []
    public private(set) var isLoaded = false
    public private(set) var loadFailed = false
    /// The value of `forwardMark` from before `forwards` was read.
    @ObservationIgnored private(set) var forwardsMark = 0
    @ObservationIgnored var forwardMark: () -> Int = { 0 }

    @ObservationIgnored private let folderRepository: any FolderRepository
    @ObservationIgnored private let hostRepository: any HostRepository
    @ObservationIgnored private let identityRepository: any IdentityRepository
    @ObservationIgnored private let forwardRepository: any ForwardRepository
    @ObservationIgnored private let routeRepository: any NetworkRouteRepository
    /// Called after every load with the saved routes, which carry the current host addresses.
    @ObservationIgnored var onRoutesLoaded: (([NetworkRouteSnapshot]) -> Void)?

    init(
        folders: any FolderRepository,
        hosts: any HostRepository,
        identities: any IdentityRepository,
        forwards: any ForwardRepository,
        routes: any NetworkRouteRepository
    ) {
        folderRepository = folders
        hostRepository = hosts
        identityRepository = identities
        forwardRepository = forwards
        routeRepository = routes
    }

    public func reload() async {
        do {
            let folders = try await folderRepository.list(kind: nil)
            let hosts = try await hostRepository.list(folderID: nil)
            let identities = try await identityRepository.list()
            let mark = forwardMark()
            let forwards = try await forwardRepository.list(folderID: nil)
            let routes = try await routeRepository.list()
            hostFolders = folders.filter { $0.kind == .hosts }
            forwardFolders = folders.filter { $0.kind == .forwards }
            self.hosts = hosts
            self.identities = identities
            forwardsMark = mark
            self.forwards = forwards
            self.routes = routes
            loadFailed = false
            onRoutesLoaded?(routes)
        } catch {
            loadFailed = true
        }
        isLoaded = true
    }

    /// The pinned hosts in pin order.
    public var pinnedHosts: [HostSnapshot] {
        hosts.filter(\.isPinned)
            .sorted { ($0.pinOrder, $0.createdAt, $0.id.uuidString) < ($1.pinOrder, $1.createdAt, $1.id.uuidString) }
    }

    public func host(_ id: UUID?) -> HostSnapshot? {
        guard let id else { return nil }
        return hosts.first { $0.id == id }
    }

    public func route(_ id: UUID?) -> NetworkRouteSnapshot? {
        guard let id else { return nil }
        return routes.first { $0.id == id }
    }

    public func routes(through host: UUID) -> [NetworkRouteSnapshot] {
        routes.filter { $0.destinationKind == .host && $0.hostID == host }
    }

    public func folder(_ id: UUID?) -> FolderSnapshot? {
        guard let id else { return nil }
        return hostFolders.first { $0.id == id } ?? forwardFolders.first { $0.id == id }
    }

    public func identity(_ id: UUID?) -> IdentitySnapshot? {
        guard let id else { return nil }
        return identities.first { $0.id == id }
    }

    public func hosts(in folder: UUID?) -> [HostSnapshot] {
        guard let folder else { return hosts }
        return hosts.filter { $0.folderID == folder }
    }

    public func hosts(using identity: UUID) -> [HostSnapshot] {
        hosts.filter { $0.identityID == identity }
    }

    /// The user name a session would log in with: the host override, else its identity's.
    public func username(for host: HostSnapshot) -> String {
        let override = host.usernameOverride.trimmingCharacters(in: .whitespaces)
        if !override.isEmpty { return override }
        return identity(host.identityID)?.username ?? ""
    }
}
