import Foundation
import Observation
import TermosDesign
import TermosSession
import TermosSSH
import TermosStore
import TermosTerminal

/// Where a session should connect: a saved host or an address typed into quick connect.
public enum SessionTarget: Sendable, Equatable, Hashable {
    case host(UUID)
    case address(QuickConnectAddress)

    public var hostID: UUID? {
        if case .host(let id) = self { return id }
        return nil
    }

    var connectTarget: ConnectTarget {
        switch self {
        case .host(let id): .host(id)
        case .address(let address):
            .address(host: address.host, port: address.port ?? StoreValidation.defaultSSHPort, user: address.user)
        }
    }
}

/// One terminal tab: the session, the terminal that shows it, and its security questions.
@MainActor
@Observable
public final class SessionHandle: Identifiable {
    public let session: Session
    public let target: SessionTarget
    public let terminal: TerminalSession
    public let security: TerminalSecurityBroker
    /// The offer to fill the saved password at a sudo prompt of this terminal.
    public let sudoFill: SudoFillOffer
    /// The window whose tab strip shows the session.
    public internal(set) var windowID: UUID
    public var isFinding = false
    /// Counts find requests, so a request while the find bar is open still moves focus to it.
    public private(set) var findRequest = 0
    public var findText = ""
    /// True while the tab shows its file browser.
    public var showsFiles = false
    /// The file browser, made the first time the tab shows it.
    var files: RemoteBrowserModel?
    /// Finder items hovering over the terminal; the terminal holds it weakly.
    let drop = TerminalDropTarget()
    /// Points added to the font size by zoom. The menu and the terminal's own Command-plus
    /// and Command-minus both change this one value, so a restyle keeps it.
    public internal(set) var zoom: Double = 0
    @ObservationIgnored var scrollback: Int

    public nonisolated let id: UUID

    init(session: Session, target: SessionTarget, terminal: TerminalSession, security: TerminalSecurityBroker, windowID: UUID) {
        self.session = session
        sudoFill = SudoFillOffer(session: session, terminal: terminal)
        id = session.id
        self.target = target
        self.terminal = terminal
        self.security = security
        self.windowID = windowID
        scrollback = 0
    }

    public var hostID: UUID? { target.hostID }

    /// Opens the find bar and puts keyboard focus in its field.
    public func showFind() {
        isFinding = true
        findRequest += 1
    }
}

/// Every open terminal tab of the app, across windows, on one shared engine.
@MainActor
@Observable
public final class SessionCenter {
    public let engine: SessionEngine
    /// Open tabs in tab order. A window shows the handles with its ID.
    public private(set) var handles: [SessionHandle] = []
    /// Whether the app draws in dark appearance; the automatic palette follows it.
    public var isDark = false {
        didSet { if isDark != oldValue { applyStyle() } }
    }
    /// The macOS accent color, which the system accent setting draws terminal selections with.
    public var systemAccent: PrismRGBA? {
        didSet { if systemAccent != oldValue { applyStyle() } }
    }

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let library: Library
    @ObservationIgnored private var observing = false

    public init(engine: SessionEngine, settings: AppSettings, library: Library) {
        self.engine = engine
        self.settings = settings
        self.library = library
        library.forwardMark = { [weak engine] in engine?.forwards.intentMark ?? 0 }
        engine.onSessionFinished = { [weak self] session in self?.finished(session) }
        engine.onHostRecordChanged = { [weak library] _ in
            Task { await library?.reload() }
        }
        engine.disconnectsOnLock = { [weak settings] in settings?.disconnectOnLock ?? false }
    }

    public var forwards: ForwardEngine { engine.forwards }

    public func handles(in window: UUID) -> [SessionHandle] {
        handles.filter { $0.windowID == window }
    }

    public func handle(_ id: UUID) -> SessionHandle? {
        handles.first { $0.id == id }
    }

    /// Tabs that hold or seek a connection.
    public var liveHandles: [SessionHandle] {
        handles.filter { $0.session.state.isLive }
    }

    /// True when quitting would end a session or forward.
    public var hasLiveWork: Bool { engine.hasLiveWork }

    @discardableResult
    public func open(_ target: SessionTarget, window: UUID) -> SessionHandle {
        observeStyle()
        let session = engine.open(target.connectTarget)
        let security = TerminalSecurityBroker()
        let host = target.hostID.flatMap { library.host($0) }
        let terminal = TerminalSession(
            io: session.io,
            appearance: TerminalStyle.appearance(settings: settings, host: host, isDark: isDark, systemAccent: systemAccent),
            policy: TerminalStyle.policy(settings: settings),
            securityDelegate: security,
            scrollbackLimit: settings.scrollbackLines)
        let handle = SessionHandle(session: session, target: target, terminal: terminal, security: security, windowID: window)
        terminal.dropDelegate = handle.drop
        let id = handle.id
        terminal.onZoomRequest = { [weak self] action in
            switch action {
            case .zoomIn: self?.zoom(id, by: 1)
            case .zoomOut: self?.zoom(id, by: -1)
            case .reset: self?.zoom(id, by: 0)
            }
        }
        handle.scrollback = settings.scrollbackLines
        handles.append(handle)
        return handle
    }

    /// Ends the session and removes its tab.
    public func close(_ id: UUID) {
        guard let handle = handle(id) else { return }
        handle.files?.close()
        handle.security.answer(false)
        handle.terminal.dispose()
        engine.close(handle.session)
        handles.removeAll { $0 === handle }
    }

    /// Shows the tab in another window.
    public func move(_ id: UUID, to window: UUID) {
        handle(id)?.windowID = window
    }

    /// Moves `id` to the slot of `target` in the tab order.
    public func reorder(_ id: UUID, before target: UUID) {
        guard id != target, let from = handles.firstIndex(where: { $0.id == id }),
              let to = handles.firstIndex(where: { $0.id == target }) else { return }
        let handle = handles.remove(at: from)
        handles.insert(handle, at: to)
    }

    /// Windows that show tabs, in the order they opened.
    @ObservationIgnored private var windows: [UUID] = []

    /// The open main windows, oldest first.
    public var windowIDs: [UUID] { windows }

    /// A window opened. It takes the tabs no open window shows, such as after the last
    /// window closed while sessions kept running.
    public func registerWindow(_ id: UUID) {
        guard !windows.contains(id) else { return }
        windows.append(id)
        for handle in handles where !windows.contains(handle.windowID) {
            handle.windowID = id
        }
    }

    /// A window closed. Its tabs move to the window opened last, or wait for the next one.
    public func unregisterWindow(_ id: UUID) {
        windows.removeAll { $0 == id }
        guard let heir = windows.last else { return }
        for handle in handles where handle.windowID == id {
            handle.windowID = heir
        }
    }

    public func zoom(_ id: UUID, by step: Double) {
        guard let handle = handle(id) else { return }
        handle.zoom = step == 0 ? 0 : handle.zoom + step
        apply(to: handle)
    }

    /// Clears the screen and scrollback, then asks the shell to draw its prompt again.
    public func clear(_ id: UUID) {
        guard let handle = handle(id) else { return }
        handle.terminal.clearBuffer()
        if handle.session.state == .connected {
            Task { try? await handle.session.io.write(Data([0x0C])) }
        }
    }

    /// Closes everything, waiting at most `deadline` for SSH processes to end.
    public func shutdown(deadline: Duration) async {
        for handle in handles {
            handle.security.answer(false)
            handle.terminal.dispose()
        }
        await engine.shutdown(deadline: deadline)
        handles.removeAll()
    }

    private func finished(_ session: Session) {
        guard let handle = handles.first(where: { $0.session === session }) else { return }
        handle.files?.close()
        handle.security.answer(false)
        handle.terminal.dispose()
        handles.removeAll { $0 === handle }
    }

    /// Starts the forwards that restore at launch, then follows edits and deletions in the library.
    public func startForwards(restoreAtLaunch: Bool) {
        forwards.restore(library.forwards, restoreAtLaunch: restoreAtLaunch)
        observeForwards()
    }

    private func observeForwards() {
        withObservationTracking {
            _ = library.forwards
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.forwards.sync(self.library.forwards, asOf: self.library.forwardsMark)
                self.observeForwards()
            }
        }
    }

    /// Terminals outside the tabs, such as agent sessions, that follow the same palette and font.
    @ObservationIgnored var styledTerminals: () -> [(hostID: UUID, terminal: TerminalSession)] = { [] } {
        didSet { observeStyle() }
    }

    func applyStyle() {
        for handle in handles { apply(to: handle) }
        for (hostID, terminal) in styledTerminals() {
            let appearance = TerminalStyle.appearance(
                settings: settings, host: library.host(hostID), isDark: isDark, systemAccent: systemAccent)
            if terminal.appearance != appearance { terminal.appearance = appearance }
        }
    }

    private func apply(to handle: SessionHandle) {
        let host = handle.hostID.flatMap { library.host($0) }
        let base = TerminalStyle.appearance(settings: settings, host: host, isDark: isDark, systemAccent: systemAccent)
        var appearance = base
        let range = TerminalAppearance.fontSizeRange
        appearance.fontSize = min(max(base.fontSize + CGFloat(handle.zoom), range.lowerBound), range.upperBound)
        handle.zoom = Double(appearance.fontSize - base.fontSize)
        if handle.terminal.appearance != appearance { handle.terminal.appearance = appearance }
        let policy = TerminalStyle.policy(settings: settings)
        if handle.terminal.policy != policy { handle.terminal.policy = policy }
        if handle.scrollback != settings.scrollbackLines {
            handle.scrollback = settings.scrollbackLines
            handle.terminal.setScrollbackLimit(settings.scrollbackLines)
        }
    }

    /// Restyles every terminal when a terminal setting or a host override changes.
    private func observeStyle() {
        guard !observing else { return }
        observing = true
        withObservationTracking {
            _ = settings.accent
            _ = settings.defaultPalette
            _ = settings.fontFamily
            _ = settings.fontSize
            _ = settings.cursorBlink
            _ = settings.clipboardWritePolicy
            _ = settings.confirmPaste
            _ = settings.scrollbackLines
            _ = library.hosts
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observing = false
                self.applyStyle()
                self.observeStyle()
            }
        }
    }
}
