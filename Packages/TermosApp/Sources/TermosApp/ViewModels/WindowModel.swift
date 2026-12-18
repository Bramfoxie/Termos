import Foundation
import Observation
import TermosStore

/// A destination in the sidebar. Codable so each window restores its own selection.
public enum SidebarItem: Hashable, Codable, Sendable {
    case home
    case sessions
    case forwards
    case routes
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
    case route(NetworkRouteSnapshot)
    case identity(IdentitySnapshot)

    public var id: UUID {
        switch self {
        case .host(let host): host.id
        case .folder(let folder): folder.id
        case .forward(let forward): forward.id
        case .route(let route): route.id
        case .identity(let identity): identity.id
        }
    }
}

/// The state of one main window: sidebar selection, terminal tabs, sheets, confirmations
/// and focus requests.
@MainActor
@Observable
public final class WindowModel {
    public let id = UUID()
    public var selection: SidebarItem = .home
    public var showsSidebar = true
    /// The tab shown in the terminal screen.
    public var activeSession: UUID?
    /// True while the window shows the terminal screen instead of the library.
    public private(set) var showsTerminal = false
    /// A live tab waiting for confirmation before it closes.
    public var pendingTabClose: UUID?
    /// An agent tab whose close waits for the user to keep or end the agent session.
    public var pendingWatchClose: UUID?
    public var sheet: WindowSheet?
    public var forwardEditor: ForwardEditorModel?
    public var routeEditor: RouteEditorModel?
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
        actions.onConnect = { [weak self] target in self?.openSession(target) }
    }

    private var center: SessionCenter { environment.sessions }

    /// The tabs of this window in tab order.
    public var tabs: [SessionHandle] { center.handles(in: id) }

    public var activeHandle: SessionHandle? {
        guard let activeSession, let handle = center.handle(activeSession), handle.windowID == id else { return nil }
        return handle
    }

    private var agents: AISessionRegistry { environment.aiAccess.sessions }

    /// Agent tabs of this window, after the user's tabs.
    public var watchTabs: [AIWatchSession] { agents.sessions.filter { $0.windowID == id } }

    public var activeWatch: AIWatchSession? {
        guard let activeSession, let watch = agents.session(activeSession), watch.windowID == id else { return nil }
        return watch
    }

    /// Every tab of this window in strip order.
    public var tabIDs: [UUID] { tabs.map(\.id) + watchTabs.map(\.id) }

    private var hasActiveTab: Bool { activeHandle != nil || activeWatch != nil }

    /// Opens a session in a new tab and shows it.
    @discardableResult
    public func openSession(_ target: SessionTarget) -> SessionHandle {
        let handle = center.open(target, window: id)
        show(handle.id)
        return handle
    }

    /// Shows a tab of any window in this one.
    public func show(_ session: UUID) {
        if center.handle(session) != nil {
            center.move(session, to: id)
        } else if agents.session(session) != nil {
            agents.showTab(session, in: id)
        } else {
            return
        }
        activeSession = session
        showsTerminal = true
    }

    public func showLibrary() {
        showsTerminal = false
    }

    /// Shows the terminal screen with the last active tab, if there is one.
    public func showTerminal() {
        if !hasActiveTab { activeSession = tabIDs.first }
        showsTerminal = hasActiveTab
    }

    /// A new tab to the host of the active tab.
    public func newTab() {
        if let watch = activeWatch {
            openSession(.host(watch.hostID))
            return
        }
        guard let handle = activeHandle else {
            focusQuickConnect()
            return
        }
        openSession(handle.target)
    }

    /// Closes the tab, asking first when its session is live.
    public func requestClose(_ session: UUID) {
        if agents.session(session) != nil {
            switch environment.settings.aiCloseBehavior {
            case .ask: pendingWatchClose = session
            case .keepAlive: closeWatch(session, endingSession: false)
            case .disconnect: closeWatch(session, endingSession: true)
            }
            return
        }
        guard let handle = center.handle(session) else { return }
        if handle.session.state.isLive {
            pendingTabClose = session
        } else {
            close(session)
        }
    }

    public func confirmTabClose() {
        guard let session = pendingTabClose else { return }
        pendingTabClose = nil
        close(session)
    }

    /// Removes an agent tab; the agent session keeps running unless `endingSession`.
    public func closeWatch(_ session: UUID, endingSession: Bool) {
        pendingWatchClose = nil
        let order = tabIDs
        if endingSession { agents.stop(session) } else { agents.hideTab(session) }
        moveOff(session, order: order)
    }

    /// The user types in a terminal of their own on the agent's host; the agent's commands
    /// are refused until the user hands the session back.
    public func takeOver(_ session: UUID) {
        guard let watch = agents.session(session) else { return }
        agents.takeOver(session)
        openSession(.host(watch.hostID))
    }

    public func handBack(_ session: UUID) {
        agents.handBack(session)
    }

    private func close(_ session: UUID) {
        let order = tabIDs
        center.close(session)
        moveOff(session, order: order)
    }

    private func moveOff(_ session: UUID, order: [UUID]) {
        guard activeSession == session else { return }
        let index = order.firstIndex(of: session) ?? 0
        let remaining = order.filter { $0 != session }
        activeSession = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
        if activeSession == nil { showsTerminal = false }
    }

    /// Selects the tab at `index`, counted from zero; the last tab for 8 and beyond, as Cmd 9 does.
    public func selectTab(at index: Int) {
        let tabs = tabIDs
        guard !tabs.isEmpty else { return }
        show(tabs[index >= 8 ? tabs.count - 1 : min(index, tabs.count - 1)])
    }

    /// Moves to the next or previous tab, wrapping around.
    public func cycleTab(by offset: Int) {
        let tabs = tabIDs
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0 == activeSession } ?? 0
        show(tabs[(current + offset + tabs.count) % tabs.count])
    }

    /// Drops the active tab when its session ended by itself in another place.
    public func validateTabs() {
        if activeSession != nil, !hasActiveTab {
            activeSession = tabIDs.first
        }
        if let pendingWatchClose, agents.session(pendingWatchClose) == nil { self.pendingWatchClose = nil }
        if showsTerminal, !hasActiveTab { showsTerminal = false }
    }

    /// The folder new hosts go into: the selected host folder, if any.
    public var selectedFolder: UUID? {
        if case .folder(let id) = selection { return id }
        return nil
    }

    public func focusQuickConnect() {
        showsTerminal = false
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

    /// Opens the host editor another window asked for, when this is the window to show it. A
    /// sheet that is already open stays. Returns whether the window has to come to the front.
    func takeHostEditRequest() -> Bool {
        let preferred = environment.preferredWindow
        guard environment.hostEdits.host != nil, preferred == nil || preferred == id,
              let host = environment.hostEdits.take() else { return false }
        if sheet == nil { editHost(host) }
        return true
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

    /// The forward editor is part of the library screen, so a terminal tab gives way to it.
    public func newForward() {
        showsTerminal = false
        selection = .forwards
        forwardEditor = ForwardEditorModel(newIn: nil, environment: environment)
    }

    /// Opens the route editor; with a host, the route goes to that saved host.
    public func newRoute(toHost host: UUID? = nil) {
        showsTerminal = false
        selection = .routes
        forwardEditor = nil
        routeEditor = RouteEditorModel(newTo: host, environment: environment)
    }

    public func editRoute(_ id: UUID) {
        guard let route = environment.library.route(id) else { return }
        routeEditor = RouteEditorModel(editing: route, environment: environment)
    }

    public func editForward(_ id: UUID) {
        guard let forward = environment.library.forwards.first(where: { $0.id == id }) else { return }
        forwardEditor = ForwardEditorModel(editing: forward, environment: environment)
    }

    /// Runs the deletion the user confirmed.
    /// Takes the target before returning, because an alert clears `pendingDeletion` right after
    /// its button action.
    @discardableResult
    public func confirmDeletion() -> Task<Void, Never>? {
        guard let pending = pendingDeletion else { return nil }
        pendingDeletion = nil
        return Task { await delete(pending) }
    }

    private func delete(_ target: PendingDeletion) async {
        switch target {
        case .host(let host):
            await actions.deleteHost(host.id)
            if case .host(let model) = sheet, model.hostID == host.id { sheet = nil }
            if let editor = routeEditor, environment.library.route(editor.routeID) == nil, !editor.isNew { routeEditor = nil }
        case .folder(let folder):
            await actions.deleteFolder(folder.id)
            if selection == .folder(folder.id) { selection = .allHosts }
        case .forward(let forward):
            await actions.deleteForward(forward.id)
            if forwardEditor?.forwardID == forward.id { forwardEditor = nil }
        case .route(let route):
            await actions.deleteRoute(route.id)
            if routeEditor?.routeID == route.id { routeEditor = nil }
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
