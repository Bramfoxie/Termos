import Foundation
import TermosStore

/// A screen that `--termos-screen` opens at launch, so screenshots are reproducible.
public enum LaunchScreen: String, Sendable, CaseIterable {
    case home
    case allHosts = "hosts"
    case folder
    case sessions
    case forwards
    case transfers
    case aiAccess = "ai"
    case hostEditor = "host-editor"
    case hostEditorLogin = "host-editor-login"
    case hostEditorAppearance = "host-editor-appearance"
    case hostEditorTerminal = "host-editor-terminal"
    case hostEditorAI = "host-editor-ai"
    case hostEditorAdvanced = "host-editor-advanced"
    case newHost = "new-host"
    case folderEditor = "folder-editor"
    case keyEditor = "key-editor"
    case forwardEditor = "forward-editor"
    case routes
    case routeEditor = "route-editor"
    case quickConnect = "quick-connect"
    case deleteHost = "delete-host"
    case settingsGeneral = "settings-general"
    case settingsTerminal = "settings-terminal"
    case settingsForwarding = "settings-forwarding"
    case settingsAI = "settings-ai"
    case settingsSecurity = "settings-security"
    case settingsBackup = "settings-backup"
    case settingsAbout = "settings-about"

    /// The host editor tab the screen opens, for the host editor screens.
    var hostEditorTab: HostEditorModel.Tab? {
        switch self {
        case .hostEditor: .general
        case .hostEditorLogin: .login
        case .hostEditorAppearance: .appearance
        case .hostEditorTerminal: .terminal
        case .hostEditorAI: .ai
        case .hostEditorAdvanced: .advanced
        default: nil
        }
    }

    var settingsPane: SettingsPane? {
        switch self {
        case .settingsGeneral: .general
        case .settingsTerminal: .terminal
        case .settingsForwarding: .forwarding
        case .settingsAI: .aiAccess
        case .settingsSecurity: .security
        case .settingsBackup: .backup
        case .settingsAbout: .about
        default: nil
        }
    }
}

/// Hidden launch arguments for development, tests and screenshots. None is shown in the UI.
///
/// Values use the `--name=value` form. AppKit treats a separate argument that does not start
/// with a dash as a document to open, and then shows no window at launch.
///
/// A release build reads only `--termos-language`, `--termos-appearance` and
/// `--termos-window-size`. Every other option injects data or relaxes a check, and exists only
/// in a debug build.
///
/// - `--termos-sample-data`: an in-memory store seeded with sample hosts.
/// - `--termos-temporary-store`: an empty in-memory store.
/// - `--termos-store-directory=<path>`: a persistent store and preferences in `path` instead of
///   Application Support, with Keychain services named after `path`.
/// - `--termos-screen=<name>`: a `LaunchScreen` to open.
/// - `--termos-language=en|ru`, `--termos-appearance=light|dark`.
/// - `--termos-window-size=<width>x<height>`.
/// - `--termos-ai-port=<port>` and `--termos-ai-token=<token>`: AI access on, with this port and
///   token. Only in a sample or temporary run, whose token store is in memory.
/// - `--termos-quick-connect=<text>`: text typed into quick connect.
/// - `--termos-seed-file=<path>`: an in-memory store seeded from a JSON file, see `SeedFile`.
///   It replaces `--termos-store-directory`, so a seed never reaches a persistent store.
/// - `--termos-open=<label>,<label>`: hosts to open in tabs of the first window.
/// - `--termos-files`: shows the file browser in the tabs that `--termos-open` opened.
/// - `--termos-hide-sidebar`: the first window starts with the sidebar hidden.
/// - `--termos-upload=<label>|<local path>|<remote folder>` and
///   `--termos-download=<label>|<remote path>|<local folder>`: transfers queued at launch;
///   each may be given more than once.
/// - `--termos-routes-demo` or `--termos-routes-demo=on`: made-up interfaces and an in-process
///   stand-in for the route helper, so routes never reach the routing table; `on` turns routes on
///   at launch.
public struct LaunchOptions: Sendable, Equatable {
    public enum StoreMode: Sendable, Equatable {
        case persistent
        case directory(URL)
        case temporary
        case sample
    }

    public enum Appearance: String, Sendable { case light, dark }

    public var storeMode: StoreMode = .persistent
    public var screen: LaunchScreen?
    public var language: AppLanguage?
    public var appearance: Appearance?
    public var windowSize: CGSize?
    public var quickConnectText: String?
    public var seedFile: URL?
    public var openHosts: [String] = []
    public var showsFiles = false
    public var hidesSidebar = false
    public var transfers: [LaunchTransfer] = []
    public var aiPort: Int?
    public var aiToken: String?
    public var routesDemo: RoutesDemo?

    public enum RoutesDemo: String, Sendable { case off, on }

    /// A transfer queued at launch.
    public struct LaunchTransfer: Sendable, Equatable {
        public var isUpload: Bool
        public var host: String
        public var source: String
        public var destination: String

        init?(_ value: String?, isUpload: Bool) {
            let parts = value?.split(separator: "|", omittingEmptySubsequences: false).map(String.init) ?? []
            guard parts.count == 3, !parts.contains(where: \.isEmpty) else { return nil }
            self.isUpload = isUpload
            host = parts[0]
            source = parts[1]
            destination = parts[2]
        }
    }

    /// The build a parse is for. Only a debug build reads the development options.
    public enum BuildConfiguration: Sendable {
        case debug
        case release

        public static var current: BuildConfiguration {
            #if DEBUG
            .debug
            #else
            .release
            #endif
        }
    }

    public init() {}

    public init(arguments: [String]) {
        self.init(arguments: arguments, configuration: .current)
    }

    public init(arguments: [String], configuration: BuildConfiguration) {
        for argument in arguments {
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
            let value = parts.count == 2 ? parts[1] : nil
            switch parts.first {
            case "--termos-language": language = value.flatMap(AppLanguage.init(rawValue:))
            case "--termos-appearance": appearance = value.flatMap(Appearance.init(rawValue:))
            case "--termos-window-size":
                let size = value?.split(separator: "x").compactMap { Double($0) } ?? []
                if size.count == 2 { windowSize = CGSize(width: size[0], height: size[1]) }
            default:
                if configuration == .debug { readDevelopmentOption(parts.first, value) }
            }
        }
        if seedFile != nil, !isIsolated { storeMode = .temporary }
    }

    private mutating func readDevelopmentOption(_ name: String?, _ value: String?) {
        switch name {
        case "--termos-sample-data": storeMode = .sample
        case "--termos-temporary-store": storeMode = .temporary
        case "--termos-store-directory":
            if let value, !value.isEmpty { storeMode = .directory(URL(fileURLWithPath: value, isDirectory: true)) }
        case "--termos-screen": screen = value.flatMap(LaunchScreen.init(rawValue:))
        case "--termos-quick-connect": quickConnectText = value
        case "--termos-seed-file":
            if let value, !value.isEmpty { seedFile = URL(fileURLWithPath: value) }
        case "--termos-open":
            openHosts = value?.split(separator: ",").map(String.init) ?? []
        case "--termos-files": showsFiles = true
        case "--termos-hide-sidebar": hidesSidebar = true
        case "--termos-upload":
            if let transfer = LaunchTransfer(value, isUpload: true) { transfers.append(transfer) }
        case "--termos-download":
            if let transfer = LaunchTransfer(value, isUpload: false) { transfers.append(transfer) }
        case "--termos-ai-port": aiPort = value.flatMap(Int.init)
        case "--termos-ai-token": aiToken = value
        case "--termos-routes-demo": routesDemo = value == "on" ? .on : .off
        default: break
        }
    }

    /// True when the run must not touch the user's store, Keychain or preferences.
    public var isIsolated: Bool {
        switch storeMode {
        case .temporary, .sample: true
        case .persistent, .directory: false
        }
    }
}
