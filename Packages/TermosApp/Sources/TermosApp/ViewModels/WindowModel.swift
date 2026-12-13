import Foundation
import Observation
import TermosStore

/// A destination in the sidebar. Codable so each window restores its own selection.
public enum SidebarItem: Hashable, Codable, Sendable {
    case home
    case sessions
    case forwards
    case transfers
    case aiAccess
    case allHosts
    case folder(UUID)
}

/// A sheet over the main window.
public enum WindowSheet: Identifiable {
    case host(HostEditorModel)
    case folder(FolderEditorModel)
    case identity(IdentityEditorModel)

    public var id: UUID {
        switch self {
        case .host(let model): model.id
        case .folder(let model): model.id
        case .identity(let model): model.id
        }
    }
}

/// A destructive action that waits for confirmation.
public enum PendingDeletion: Identifiable {
    case host(HostSnapshot)
    case folder(FolderSnapshot)
    case forward(ForwardSnapshot)
    case identity(IdentitySnapshot)

    public var id: UUID {
        switch self {
        case .host(let host): host.id
        case .folder(let folder): folder.id
        case .forward(let forward): forward.id
        case .identity(let identity): identity.id
        }
    }
}

/// The state of one main window: sidebar selection, sheets, confirmations and focus requests.
@MainActor
@Observable
public final class WindowModel {
    public var selection: SidebarItem = .home
    public var sheet: WindowSheet?
    public var forwardEditor: ForwardEditorModel?
    public var pendingDeletion: PendingDeletion?
    /// Increments when quick connect should take keyboard focus.
    public private(set) var quickConnectFocusRequest = 0
    /// Increments when the search field of the current screen should take keyboard focus.
    public private(set) var searchFocusRequest = 0

    public let actions: LibraryActions
    public let quickConnect: QuickConnectModel
    @ObservationIgnored public let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
        actions = LibraryActions(environment: environment)
        quickConnect = QuickConnectModel(environment: environment)
    }

    /// The folder new hosts go into: the selected host folder, if any.
    public var selectedFolder: UUID? {
        if case .folder(let id) = selection { return id }
        return nil
    }

    public func focusQuickConnect() {
        selection = .home
        quickConnectFocusRequest += 1
    }

    public func focusSearch() {
        switch selection {
        case .home: quickConnectFocusRequest += 1
        default: searchFocusRequest += 1
        }
    }

    public func newHost(address: QuickConnectAddress? = nil) {
        sheet = .host(HostEditorModel(newIn: selectedFolder, address: address, environment: environment))
    }

    public func editHost(_ id: UUID) {
        guard let host = environment.library.host(id) else { return }
        sheet = .host(HostEditorModel(editing: host, environment: environment))
    }

    public func newFolder(_ kind: FolderKind = .hosts) {
        sheet = .folder(FolderEditorModel(newOf: kind, environment: environment))
    }

    public func editFolder(_ id: UUID) {
        guard let folder = environment.library.folder(id) else { return }
        sheet = .folder(FolderEditorModel(editing: folder, environment: environment))
    }

    public func newIdentity() {
        sheet = .identity(IdentityEditorModel(new: environment))
    }

    public func newForward() {
        selection = .forwards
        forwardEditor = ForwardEditorModel(newIn: nil, environment: environment)
    }

    public func editForward(_ id: UUID) {
        guard let forward = environment.library.forwards.first(where: { $0.id == id }) else { return }
        forwardEditor = ForwardEditorModel(editing: forward, environment: environment)
    }

    /// Runs the deletion the user confirmed.
    public func confirmDeletion() async {
        guard let pending = pendingDeletion else { return }
        pendingDeletion = nil
        switch pending {
        case .host(let host):
            await actions.deleteHost(host.id)
            if case .host(let model) = sheet, model.hostID == host.id { sheet = nil }
        case .folder(let folder):
            await actions.deleteFolder(folder.id)
            if selection == .folder(folder.id) { selection = .allHosts }
        case .forward(let forward):
            await actions.deleteForward(forward.id)
            if forwardEditor?.forwardID == forward.id { forwardEditor = nil }
        case .identity(let identity):
            await actions.deleteIdentity(identity.id)
        }
    }

    /// Falls back to all hosts when the selected folder no longer exists.
    public func validateSelection() {
        if case .folder(let id) = selection, environment.library.isLoaded, environment.library.folder(id) == nil {
            selection = .allHosts
        }
    }
}
