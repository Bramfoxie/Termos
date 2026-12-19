import Foundation
import Observation
import TermosBackup
import TermosStore

/// The records of the store as the windows show them. Every window reads the same library,
/// so a change saved in one window appears in all of them after `reload()`.
@MainActor
@Observable
public final class Library {
    public private(set) var hosts: [HostSnapshot] = []
    public private(set) var hostFolders: [FolderSnapshot] = []
    public private(set) var forwardFolders: [FolderSnapshot] = []
    public private(set) var keys: [KeySnapshot] = []
    /// Passwords of former shared logins that no host used when they were converted.
    public private(set) var savedPasswords: [SavedPasswordSnapshot] = []
    public private(set) var forwards: [ForwardSnapshot] = []
    public private(set) var routes: [NetworkRouteSnapshot] = []
    /// Copies made in this run from a host with a saved password, which the copy does not get.
    public private(set) var copiesWithoutPassword: Set<UUID> = []
    public private(set) var isLoaded = false
    public private(set) var loadFailed = false
    /// The value of `forwardMark` from before `forwards` was read.
    @ObservationIgnored private(set) var forwardsMark = 0
    @ObservationIgnored var forwardMark: () -> Int = { 0 }

    @ObservationIgnored private let folderRepository: any FolderRepository
    @ObservationIgnored private let hostRepository: any HostRepository
    @ObservationIgnored private let keyRepository: any KeyRepository
    @ObservationIgnored private let savedPasswordRepository: any SavedPasswordRepository
    @ObservationIgnored private let forwardRepository: any ForwardRepository
    @ObservationIgnored private let routeRepository: any NetworkRouteRepository
    /// Called after every load with the saved routes, which carry the current host addresses.
    @ObservationIgnored var onRoutesLoaded: (([NetworkRouteSnapshot]) -> Void)?
    @ObservationIgnored var beforePublishingRestoredForwards: (([UUID]) -> Void)?
    @ObservationIgnored private var loadRevision = 0
    @ObservationIgnored private var restoring = false
    // Keep the running destination of existing routes when a backup changes their host address.
    @ObservationIgnored private var routeOverrides: [UUID: (saved: NetworkRouteSnapshot, running: NetworkRouteSnapshot)] = [:]

    init(
        folders: any FolderRepository,
        hosts: any HostRepository,
        keys: any KeyRepository,
        savedPasswords: any SavedPasswordRepository,
        forwards: any ForwardRepository,
        routes: any NetworkRouteRepository
    ) {
        folderRepository = folders
        hostRepository = hosts
        keyRepository = keys
        savedPasswordRepository = savedPasswords
        forwardRepository = forwards
        routeRepository = routes
    }

    func markCopyWithoutPassword(_ id: UUID) {
        copiesWithoutPassword.insert(id)
    }

    public func reload() async {
        guard !restoring else { return }
        await load(restored: [])
    }

    func restoreBackup(_ apply: () async throws -> BackupApplyResult) async throws -> BackupApplyResult {
        guard !restoring else { throw BackupError.stalePreview }
        restoring = true
        loadRevision += 1
        defer { restoring = false }
        let result = try await apply()
        await load(restored: result.restored)
        return result
    }

    private func load(restored: [BackupRecord]) async {
        loadRevision += 1
        let revision = loadRevision
        let restoredForwards = Set(restored.filter { $0.kind == .forward }.map(\.id))
        let restoredRoutes = Set(restored.filter { $0.kind == .route }.map(\.id))
        do {
            let folders = try await folderRepository.list(kind: nil)
            let hosts = try await hostRepository.list(folderID: nil)
            let keys = try await keyRepository.list()
            let savedPasswords = try await savedPasswordRepository.list()
            let mark = forwardMark()
            let forwards = try await forwardRepository.list(folderID: nil)
            let routes = try await routeRepository.list()
            guard revision == loadRevision else { return }
            if !restoredForwards.isEmpty {
                let previous = Dictionary(uniqueKeysWithValues: self.forwards.map { ($0.id, $0) })
                beforePublishingRestoredForwards?(forwards.compactMap { next in
                    guard restoredForwards.contains(next.id), let old = previous[next.id],
                          old.kind != next.kind || old.hostID != next.hostID || old.rules != next.rules
                    else { return nil }
                    return next.id
                })
            }
            let runtimeRoutes = routesForRuntime(routes, afterRestoring: restoredRoutes, backup: !restored.isEmpty)
            hostFolders = folders.filter { $0.kind == .hosts }
            forwardFolders = folders.filter { $0.kind == .forwards }
            self.hosts = hosts
            self.keys = keys
            self.savedPasswords = savedPasswords
            forwardsMark = mark
            self.forwards = forwards
            self.routes = routes
            loadFailed = false
            onRoutesLoaded?(runtimeRoutes)
        } catch {
            guard revision == loadRevision else { return }
            if !restoredForwards.isEmpty { beforePublishingRestoredForwards?(Array(restoredForwards)) }
            if !restoredRoutes.isEmpty {
                onRoutesLoaded?(routes.filter { !restoredRoutes.contains($0.id) }.map { routeOverrides[$0.id]?.running ?? $0 })
            }
            loadFailed = true
        }
        isLoaded = true
    }

    private func routesForRuntime(
        _ saved: [NetworkRouteSnapshot], afterRestoring restored: Set<UUID>, backup: Bool
    ) -> [NetworkRouteSnapshot] {
        let previous = Dictionary(uniqueKeysWithValues: routes.map { ($0.id, $0) })
        var overrides: [UUID: (saved: NetworkRouteSnapshot, running: NetworkRouteSnapshot)] = [:]
        for route in saved where !restored.contains(route.id) {
            let existing = routeOverrides[route.id]
            if backup, let old = previous[route.id], old.hostAddress != route.hostAddress, old.enabled {
                overrides[route.id] = (route, existing?.running ?? old)
            } else if let existing, existing.saved == route {
                overrides[route.id] = existing
            }
        }
        routeOverrides = overrides
        return saved.map { overrides[$0.id]?.running ?? $0 }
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

    /// A section of any host folder.
    public func section(_ id: UUID?) -> FolderSectionSnapshot? {
        guard let id else { return nil }
        return hostFolders.lazy.compactMap { $0.section(id) }.first
    }

    public func key(_ id: UUID?) -> KeySnapshot? {
        guard let id else { return nil }
        return keys.first { $0.id == id }
    }

    public func hosts(in folder: UUID?) -> [HostSnapshot] {
        guard let folder else { return hosts }
        return hosts.filter { $0.folderID == folder }
    }

    public func hosts(using key: UUID) -> [HostSnapshot] {
        hosts.filter { $0.authMethod == .key && $0.keyID == key }
    }
}
