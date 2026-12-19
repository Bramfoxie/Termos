import Foundation
import Observation
import TermosRoutes
import TermosStore

/// Changes to hosts, folders and forwards that several screens offer: delete, duplicate,
/// move, reorder, pin. Each change reloads the library; a failure is kept in `failure`
/// for the window to show.
@MainActor
@Observable
public final class LibraryActions {
    public var failure: ActionFailure?
    /// Opens a session in the window that owns these actions.
    @ObservationIgnored public var onConnect: ((SessionTarget) -> Void)?

    @ObservationIgnored let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    private var library: Library { environment.library }

    @discardableResult
    public func deleteHost(_ id: UUID) async -> Bool {
        await perform { try await environment.hosts.delete(id) }
    }

    /// Saves a copy of the host named `label` and returns it. The copy keeps the user name, the
    /// login method and the key, but not the saved password.
    @discardableResult
    public func duplicateHost(_ host: HostSnapshot, label: String) async -> HostSnapshot? {
        var created: HostSnapshot?
        var copy = HostEdit(host)
        copy.label = label
        let input = NewHost(copy)
        await perform {
            created = try await environment.hosts.create(input)
        }
        if let created, host.hasPassword { library.markCopyWithoutPassword(created.id) }
        return created
    }

    public func moveHost(_ id: UUID, toFolder folder: UUID?) async {
        guard let host = library.host(id), host.folderID != folder else { return }
        await perform {
            _ = try await HostEdit.modify(id, in: environment.hosts) { $0.folderID = folder }
        }
    }

    /// Moves `id` to the slot of `target` among `visible` hosts, or to the end with no target.
    public func moveHost(_ id: UUID, before target: UUID?, visible: [UUID]) async {
        guard let order = Ordering.move(id, before: target, visible: visible, all: library.hosts.map(\.id)) else { return }
        await perform { _ = try await environment.hosts.reorder(order) }
    }

    public func stepHost(_ id: UUID, by offset: Int, visible: [UUID]) async {
        guard let order = Ordering.step(id, by: offset, visible: visible, all: library.hosts.map(\.id)) else { return }
        await perform { _ = try await environment.hosts.reorder(order) }
    }

    public func isPinned(_ id: UUID) -> Bool { library.host(id)?.isPinned ?? false }

    public func setPinned(_ pinned: Bool, host id: UUID) async {
        await perform { _ = try await environment.hosts.setPinned(pinned, for: id) }
    }

    /// Moves the pinned host `id` to the slot of the pinned host `target`.
    public func movePinned(_ id: UUID, before target: UUID) async {
        let pinned = library.pinnedHosts.map(\.id)
        guard let order = Ordering.move(id, before: target, visible: pinned, all: pinned) else { return }
        await perform { _ = try await environment.hosts.reorderPinned(order) }
    }

    /// Deletes the folder. Its hosts or forwards stay and lose the folder.
    public func deleteFolder(_ id: UUID) async {
        await perform { try await environment.folders.delete(id) }
    }

    public func moveFolder(_ id: UUID, before target: UUID?, kind: FolderKind) async {
        let visible = (kind == .hosts ? library.hostFolders : library.forwardFolders).map(\.id)
        let all = (library.hostFolders + library.forwardFolders).sorted { $0.sortIndex < $1.sortIndex }.map(\.id)
        guard let order = Ordering.move(id, before: target, visible: visible, all: all) else { return }
        await perform { _ = try await environment.folders.reorder(order) }
    }

    public func stepFolder(_ id: UUID, by offset: Int, kind: FolderKind) async {
        let visible = (kind == .hosts ? library.hostFolders : library.forwardFolders).map(\.id)
        let all = (library.hostFolders + library.forwardFolders).sorted { $0.sortIndex < $1.sortIndex }.map(\.id)
        guard let order = Ordering.step(id, by: offset, visible: visible, all: all) else { return }
        await perform { _ = try await environment.folders.reorder(order) }
    }

    @discardableResult
    public func deleteForward(_ id: UUID) async -> Bool {
        await perform { try await environment.forwards.delete(id) }
    }

    @discardableResult
    public func deleteRoute(_ id: UUID) async -> Bool {
        await perform { try await environment.routes.delete(id) }
    }

    public func setRouteEnabled(_ enabled: Bool, route id: UUID) async {
        await perform { _ = try await environment.routes.setEnabled(enabled, for: id) }
    }

    /// Lets the route take the place of a route that Termos did not add.
    public func replaceExistingRoute(_ id: UUID) async {
        await perform { _ = try await environment.routes.setReplacesExisting(true, for: id) }
    }

    /// Saves `interface` as a further identity of the route's interface, after the user confirmed
    /// that it is the same connection.
    public func useInterface(_ interface: NetworkInterface, forRoute id: UUID) async {
        await perform { _ = try await environment.routes.addInterfaceIdentity(RouteRules.saved(interface.identity), for: id) }
    }

    @discardableResult
    public func duplicateForward(_ forward: ForwardSnapshot, name: String) async -> ForwardSnapshot? {
        var created: ForwardSnapshot?
        await perform {
            created = try await environment.forwards.create(NewForward(
                name: name,
                hostID: forward.hostID,
                folderID: forward.folderID,
                kind: forward.kind,
                rules: forward.rules.map { ForwardRule(bindAddress: $0.bindAddress, listenPort: $0.listenPort, destinationHost: $0.destinationHost, destinationPort: $0.destinationPort) },
                enabled: false,
                autoStart: forward.autoStart,
                tint: forward.tint
            ))
        }
        return created
    }

    public func moveForward(_ id: UUID, toFolder folder: UUID?) async {
        guard let forward = library.forwards.first(where: { $0.id == id }), forward.folderID != folder else { return }
        await perform {
            var edit = ForwardEdit(forward)
            edit.folderID = folder
            _ = try await environment.forwards.update(id, edit)
        }
    }

    public func moveForward(_ id: UUID, before target: UUID?, visible: [UUID]) async {
        guard let order = Ordering.move(id, before: target, visible: visible, all: library.forwards.map(\.id)) else { return }
        await perform { _ = try await environment.forwards.reorder(order) }
    }

    /// Stores the intent and starts or stops the forward.
    public func setForwardEnabled(_ enabled: Bool, forward id: UUID) async {
        await perform {
            let updated = try await environment.forwards.setEnabled(enabled, for: id)
            environment.sessions.forwards.intentChanged(updated)
        }
    }

    @discardableResult
    public func deleteKey(_ id: UUID) async -> Bool {
        await perform { try await environment.keys.delete(id) }
    }

    @discardableResult
    public func deleteSavedPassword(_ id: UUID) async -> Bool {
        await perform { try await environment.savedPasswords.delete(id) }
    }

    public func connect(_ target: SessionTarget) {
        onConnect?(target)
    }

    @discardableResult
    private func perform(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            await library.reload()
            return true
        } catch {
            failure = ActionFailure(error: error)
            await library.reload()
            return false
        }
    }
}

/// A failed action, shown as an alert by the window that started it.
public struct ActionFailure: Identifiable, Sendable {
    public let id = UUID()
    public let error: any Error
}
