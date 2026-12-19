import AppKit
import SwiftUI
import TermosDesign
import TermosStore
import TermosTerminal

public struct TermosScenes: Scene {
    let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var body: some Scene {
        let localizer = environment.settings.localizer
        let launch = environment.launch
        WindowGroup(id: MainWindowID.value) {
            MainWindow(environment: environment)
                .appRoot(environment: environment, localizer: localizer)
        }
        .defaultSize(launch.windowSize ?? CGSize(width: 1280, height: 820))
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            TermosCommands(localizer: localizer, settingsNavigation: environment.settingsNavigation)
        }

        Settings {
            SettingsWindow(environment: environment)
                .appRoot(environment: environment, localizer: localizer)
        }
        .windowResizability(.contentSize)
    }
}

enum MainWindowID {
    static let value = "main"
}

extension View {
    func appRoot(environment: AppEnvironment, localizer: Localizer) -> some View {
        modifier(AppRootModifier(environment: environment, localizer: localizer))
    }
}

private struct AppRootModifier: ViewModifier {
    let environment: AppEnvironment
    let localizer: Localizer

    @State private var systemAccent = readSystemAccent()

    func body(content: Content) -> some View {
        content
            .environment(\.appEnvironment, environment)
            .environment(\.localizer, localizer)
            .environment(\.locale, localizer.locale)
            .environment(\.prismAccent, environment.settings.accent)
            .environment(\.prismSystemAccent, systemAccent)
            .preferredColorScheme(colorScheme)
            .tint(PrismColorToken.accent)
            .onReceive(NotificationCenter.default.publisher(for: NSColor.systemColorsDidChangeNotification)) { _ in
                systemAccent = Self.readSystemAccent()
            }
            .onChange(of: systemAccent, initial: true) { environment.sessions.systemAccent = systemAccent }
            .task { await environment.start() }
    }

    private static func readSystemAccent() -> PrismRGBA? {
        guard let color = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return nil }
        return PrismRGBA(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
    }

    private var colorScheme: ColorScheme? {
        switch environment.launch.appearance {
        case .light: .light
        case .dark: .dark
        case nil: nil
        }
    }
}

/// Closures a focused main window offers to the menu commands.
struct WindowActions {
    var newHost: () -> Void
    var newFolder: () -> Void
    var newForward: () -> Void
    var quickConnect: () -> Void
    var find: () -> Void
    var newTab: () -> Void
    /// Closes the active tab, or the window when the library is shown.
    var close: () -> Void
    var selectTab: (Int) -> Void
    var cycleTab: (Int) -> Void
    var showHome: () -> Void
    var showTerminal: () -> Void
    var zoom: (Double) -> Void
    var clear: () -> Void
    /// The terminal that Copy, Paste and Select All act on: the active tab's, while the
    /// terminal is shown and no text field is being edited.
    var editingTerminal: () -> TerminalSession?
    var hasTabs: Bool
    var showsTerminal: Bool
    var showsSidebar: Bool
    var toggleSidebar: () -> Void
    var toggleFiles: () -> Void
    var showTransfers: () -> Void

    @MainActor
    init(model: WindowModel) {
        let center = model.environment.sessions
        newHost = { model.newHost() }
        newFolder = { model.newFolder(model.selection == .forwards ? .forwards : .hosts) }
        newForward = { model.newForward() }
        quickConnect = { model.focusQuickConnect() }
        find = {
            if model.showsTerminal, let handle = model.activeHandle {
                handle.showFind()
            } else {
                model.focusSearch()
            }
        }
        newTab = { model.newTab() }
        close = {
            if model.showsTerminal, let id = model.activeSession {
                model.requestClose(id)
            } else {
                NSApp.keyWindow?.performClose(nil)
            }
        }
        selectTab = { model.selectTab(at: $0) }
        cycleTab = { model.cycleTab(by: $0) }
        showHome = { model.showLibrary() }
        showTerminal = { model.showTerminal() }
        zoom = { step in
            if let watch = model.activeWatch {
                if step > 0 { watch.terminal.zoomIn() } else if step < 0 { watch.terminal.zoomOut() } else { watch.terminal.resetZoom() }
            } else if let id = model.activeSession {
                center.zoom(id, by: step)
            }
        }
        clear = { if let id = model.activeSession { center.clear(id) } }
        editingTerminal = {
            guard model.showsTerminal, let handle = model.activeHandle else { return nil }
            if NSApp.keyWindow?.firstResponder is NSText { return nil }
            return handle.terminal
        }
        hasTabs = !model.tabIDs.isEmpty
        showsTerminal = model.showsTerminal
        showsSidebar = model.showsSidebar
        toggleSidebar = { model.showsSidebar.toggle() }
        toggleFiles = { model.activeHandle?.showsFiles.toggle() }
        showTransfers = {
            model.selection = .transfers
            model.showLibrary()
        }
    }
}

extension FocusedValues {
    @Entry var windowActions: WindowActions?
}

struct TermosCommands: Commands {
    let localizer: Localizer
    let settingsNavigation: SettingsNavigation
    @FocusedValue(\.windowActions) private var actions
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(localizer(.menuAbout)) {
                settingsNavigation.open(.about) { openSettings() }
            }
        }
        CommandGroup(replacing: .newItem) {
            Button(localizer(.menuNewHost)) { actions?.newHost() }
                .keyboardShortcut("n")
                .disabled(actions == nil)
            Button(localizer(.menuNewFolder)) { actions?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(actions == nil)
            Button(localizer(.menuNewForward)) { actions?.newForward() }
                .disabled(actions == nil)
            Divider()
            Button(localizer(.menuNewWindow)) { openWindow(id: MainWindowID.value) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button(localizer(.menuQuickConnect)) { actions?.quickConnect() }
                .keyboardShortcut("k")
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button(localizer(.menuCloseTab)) { actions?.close() }
                .keyboardShortcut("w")
        }
        CommandGroup(replacing: .pasteboard) {
            Button(localizer(.menuCut)) { send(#selector(NSText.cut(_:))) }
                .keyboardShortcut("x")
            Button(localizer(.menuCopy)) {
                if let terminal = actions?.editingTerminal() { terminal.copySelection() } else { send(#selector(NSText.copy(_:))) }
            }
            .keyboardShortcut("c")
            Button(localizer(.menuPaste)) {
                if let terminal = actions?.editingTerminal() { terminal.pasteFromClipboard() } else { send(#selector(NSText.paste(_:))) }
            }
            .keyboardShortcut("v")
            Button(localizer(.menuSelectAll)) {
                if let terminal = actions?.editingTerminal() { terminal.selectAll() } else { send(#selector(NSText.selectAll(_:))) }
            }
            .keyboardShortcut("a")
            Divider()
            Button(localizer(.menuFind)) { actions?.find() }
                .keyboardShortcut("f")
                .disabled(actions == nil)
        }
        CommandMenu(localizer(.menuTerminal)) {
            Button(localizer(.menuNewTab)) { actions?.newTab() }
                .keyboardShortcut("t")
                .disabled(actions == nil)
            Divider()
            Button(localizer(.menuShowHome)) { actions?.showHome() }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(actions?.showsTerminal != true)
            Button(localizer(.menuNextTab)) { actions?.cycleTab(1) }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(actions?.hasTabs != true)
            Button(localizer(.menuPreviousTab)) { actions?.cycleTab(-1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(actions?.hasTabs != true)
            ForEach(1..<10) { number in
                Button(localizer(.menuSelectTab, number)) { actions?.selectTab(number - 1) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))))
                    .disabled(actions?.hasTabs != true)
            }
            Divider()
            Button(localizer(.menuZoomIn)) { actions?.zoom(1) }
                .keyboardShortcut("+")
                .disabled(actions?.showsTerminal != true)
            Button(localizer(.menuZoomOut)) { actions?.zoom(-1) }
                .keyboardShortcut("-")
                .disabled(actions?.showsTerminal != true)
            Button(localizer(.menuActualSize)) { actions?.zoom(0) }
                .keyboardShortcut("0")
                .disabled(actions?.showsTerminal != true)
            Divider()
            Button(localizer(.menuFiles)) { actions?.toggleFiles() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(actions?.showsTerminal != true)
            Button(localizer(.menuTransfers)) { actions?.showTransfers() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(actions == nil)
            Divider()
            Button(localizer(.menuClearScreen)) { actions?.clear() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(actions?.showsTerminal != true)
        }
        CommandGroup(replacing: .sidebar) {
            Button(localizer(actions?.showsSidebar == false ? .menuShowSidebar : .menuHideSidebar)) { actions?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .disabled(actions == nil || actions?.showsTerminal == true)
        }
        ToolbarCommands()
        InspectorCommands()
    }

    /// Sends a standard edit action to the first responder, such as a text field.
    private func send(_ action: Selector) {
        NSApp.sendAction(action, to: nil, from: nil)
    }
}
