import AppKit
import SwiftUI
import TermosDesign
import TermosStore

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
            TermosCommands(localizer: localizer)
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

    func body(content: Content) -> some View {
        content
            .environment(\.appEnvironment, environment)
            .environment(\.localizer, localizer)
            .environment(\.locale, localizer.locale)
            .preferredColorScheme(colorScheme)
            .tint(PrismColorToken.accent)
            .task { await environment.start() }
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

    @MainActor
    init(model: WindowModel) {
        newHost = { model.newHost() }
        newFolder = { model.newFolder(model.selection == .forwards ? .forwards : .hosts) }
        newForward = { model.newForward() }
        quickConnect = { model.focusQuickConnect() }
        find = { model.focusSearch() }
    }
}

extension FocusedValues {
    @Entry var windowActions: WindowActions?
}

struct TermosCommands: Commands {
    let localizer: Localizer
    @FocusedValue(\.windowActions) private var actions
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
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
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(localizer(.menuFind)) { actions?.find() }
                .keyboardShortcut("f")
                .disabled(actions == nil)
        }
        SidebarCommands()
        ToolbarCommands()
        InspectorCommands()
    }
}
