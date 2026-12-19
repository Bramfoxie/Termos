import Foundation
import os
import SwiftData
import SwiftUI
import TermosBackup
import TermosCore
import TermosRoutes
import TermosSession
import TermosSSH
import TermosStore

/// Where saved passwords and keys are kept for this run.
public enum SecretStorageStatus: Sendable, Equatable {
    /// The data protection Keychain of this Mac.
    case keychain
    /// The login Keychain, which builds without an application identifier use.
    case loginKeychain
    /// Secrets are held in memory and lost when the app quits.
    case temporary(TemporarySecretsReason)

    /// True when secrets survive a restart.
    public var isPersistent: Bool {
        switch self {
        case .keychain, .loginKeychain: true
        case .temporary: false
        }
    }
}

public enum TemporarySecretsReason: Sendable, Equatable {
    /// Neither Keychain can be used by this build.
    case keychainUnavailable
    /// The Keychain answered with an error.
    case keychainFailed
    /// A sample or temporary run that must not touch the Keychain.
    case isolatedRun
}

/// Where hosts, folders and forwards are stored for this run.
public enum RecordStorageStatus: Sendable, Equatable {
    case persistent(URL)
    /// An in-memory store for a sample or temporary run.
    case temporary
    /// The store file needs a migration, but another Termos has it open. Nothing was changed.
    case inUse(URL)
    /// The store file in the directory could not be opened. The directory is nil when it is unknown.
    case openFailed(URL?)

    /// True when the store file is not open. The window then shows why instead of the library, and
    /// the empty in-memory store of the run is never shown as the user's data.
    public var isUnavailable: Bool {
        switch self {
        case .persistent, .temporary: false
        case .inUse, .openFailed: true
        }
    }
}

/// The stores a run uses for secrets and for the AI token.
struct SecretStorageChoice {
    let secrets: any SecretStore
    let tokens: any SecretStore
    let status: SecretStorageStatus
    /// Moves from the login Keychain into the stores above, set only when those are the data protection Keychain.
    var migrations: [SecretMigration] = []
}

/// Every long-lived dependency of the app, created once in the app target and passed down.
@MainActor
public final class AppEnvironment {
    public let folders: any FolderRepository
    public let hosts: any HostRepository
    public let keys: any KeyRepository
    public let savedPasswords: any SavedPasswordRepository
    public let forwards: any ForwardRepository
    public let routes: any NetworkRouteRepository
    /// Routes of this run. MCP clients have no access to it.
    public let routing: RouteController
    public let secretStatus: SecretStorageStatus
    public let recordStatus: RecordStorageStatus
    public let settings: AppSettings
    public let library: Library
    let backup: BackupService?
    /// Terminal tabs and forwards of every window, on one SSH engine.
    public let sessions: SessionCenter
    public let quit = QuitCoordinator()
    public let settingsNavigation = SettingsNavigation()
    public let hostEdits = HostEditRequests()
    /// Uploads and downloads of every window, on the same SSH engine.
    public let transfers: TransferCenter
    public let aiAccess: AIAccessCenter
    public let aiTokens: AITokenStore
    public let authenticator: any OwnerAuthenticator
    public let pasteboard: any Pasteboard
    public let clipboard: ClipboardGuard
    public let sleeper: any Sleeper
    public let launch: LaunchOptions
    /// Where OpenSSH keeps trusted host keys and control sockets for this run.
    public let sshStateDirectory: URL?

    private let defaults: UserDefaults
    private let secretMigrations: [SecretMigration]
    private let credentialMigration: CredentialMigration

    public init(
        container: ModelContainer,
        secretStore: any SecretStore,
        tokenStore: any SecretStore,
        secretStatus: SecretStorageStatus,
        secretMigrations: [SecretMigration] = [],
        recordStatus: RecordStorageStatus,
        defaults: UserDefaults,
        transport: any SSHTransport = UnavailableTransport(),
        sshStateDirectory: URL? = nil,
        notifier: any TransferNotifier = SilentTransferNotifier(),
        authenticator: any OwnerAuthenticator = DeviceOwnerAuthenticator(),
        pasteboard: any Pasteboard = SystemPasteboard(),
        sleeper: any Sleeper = TaskSleeper(),
        launch: LaunchOptions = LaunchOptions(),
        routing: RouteController? = nil
    ) {
        folders = LiveFolderRepository(container: container)
        hosts = LiveHostRepository(container: container, secretStore: secretStore)
        keys = LiveKeyRepository(container: container, secretStore: secretStore)
        savedPasswords = LiveSavedPasswordRepository(container: container, secretStore: secretStore)
        credentialMigration = CredentialMigration(container: container, secretStore: secretStore)
        forwards = LiveForwardRepository(container: container)
        routes = LiveNetworkRouteRepository(container: container)
        let routeController = routing ?? RouteSetup.inert()
        self.routing = routeController
        self.secretStatus = secretStatus
        self.secretMigrations = secretMigrations
        self.recordStatus = recordStatus
        settings = AppSettings(defaults: defaults)
        self.defaults = defaults
        library = Library(
            folders: folders, hosts: hosts, keys: keys, savedPasswords: savedPasswords, forwards: forwards, routes: routes)
        library.onRoutesLoaded = { [weak routeController] routes in
            routeController?.setRules(RouteRules.rules(from: routes))
        }
        if let language = launch.language { settings.language = language }
        let engine = SessionEngine(
            transport: transport,
            resolver: StoreRouteResolver(hosts: hosts),
            saver: StoreSecretSaver(hosts: hosts, keys: keys),
            hosts: hosts,
            forwardRepository: forwards,
            messages: SessionMarkers.messages(settings.localizer))
        sessions = SessionCenter(engine: engine, settings: settings, library: library)
        library.beforePublishingRestoredForwards = { [weak sessions] ids in
            for id in ids { sessions?.forwards.stop(id) }
        }
        self.sshStateDirectory = sshStateDirectory
        backup = sshStateDirectory.map {
            BackupService(library: LiveLibraryArchiveRepository(container: container), secrets: secretStore,
                          hostKeys: OpenSSHBackupHostKeyStore(stateDirectory: $0))
        }
        transfers = TransferCenter(engine: engine.transfers, library: library, settings: settings, notifier: notifier)
        aiTokens = AITokenStore(store: tokenStore)
        aiAccess = AIAccessCenter(
            settings: settings, library: library, sessionCenter: sessions, hosts: hosts,
            folders: folders, forwardRepository: forwards, tokens: aiTokens, sleeper: sleeper)
        aiAccess.preferredWindow = { [weak sessions, weak quit] in
            Self.preferredWindow(sessions: sessions, quit: quit)
        }
        aiAccess.onAttention = { [weak settings] attention in
            guard let settings, !notifier.appIsActive else { return }
            notifier.prepare()
            notifier.post(id: UUID(), title: Self.title(of: attention, settings.localizer), body: Self.body(of: attention, settings.localizer))
        }
        self.authenticator = authenticator
        self.pasteboard = pasteboard
        clipboard = ClipboardGuard(pasteboard: pasteboard, sleeper: sleeper)
        self.sleeper = sleeper
        self.launch = launch
    }

    /// The main window that was key last, or the first one.
    var preferredWindow: UUID? { Self.preferredWindow(sessions: sessions, quit: quit) }

    private static func preferredWindow(sessions: SessionCenter?, quit: QuitCoordinator?) -> UUID? {
        let windows = sessions?.windowIDs ?? []
        if let last = quit?.lastKeyWindow, windows.contains(last) { return last }
        return windows.first
    }

    private static func title(of attention: AIAttention, _ l: Localizer) -> String {
        switch attention {
        case .approval: l(.agentNotificationApprovalTitle)
        case .connection: l(.agentNotificationConnectionTitle)
        }
    }

    private static func body(of attention: AIAttention, _ l: Localizer) -> String {
        switch attention {
        case .approval(_, _, let host): l(.agentNotificationApprovalBody, host)
        case .connection(_, _, let host): l(.agentNotificationConnectionBody, host)
        }
    }

    /// An isolated environment with an in-memory store and in-memory secrets, for tests and previews.
    public static func inMemory(
        defaults: UserDefaults,
        secretStore: any SecretStore = InMemorySecretStore(),
        tokenStore: any SecretStore = InMemorySecretStore(),
        secretMigrations: [SecretMigration] = [],
        authenticator: any OwnerAuthenticator = DeviceOwnerAuthenticator(),
        pasteboard: any Pasteboard = SystemPasteboard(),
        sleeper: any Sleeper = TaskSleeper(),
        transport: any SSHTransport = UnavailableTransport(),
        notifier: any TransferNotifier = SilentTransferNotifier()
    ) throws -> AppEnvironment {
        AppEnvironment(
            container: try makeStoreContainer(inMemory: true),
            secretStore: secretStore,
            tokenStore: tokenStore,
            secretStatus: .temporary(.isolatedRun),
            secretMigrations: secretMigrations,
            recordStatus: .temporary,
            defaults: defaults,
            transport: transport,
            notifier: notifier,
            authenticator: authenticator,
            pasteboard: pasteboard,
            sleeper: sleeper
        )
    }

    /// The environment of a running app, chosen by the launch options.
    public static func live(launch: LaunchOptions) -> AppEnvironment {
        let log = AppLog(category: .app).logger
        // A store directory gets its own preferences and Keychain services. Sharing them with the
        // default store would let orphan cleanup delete the default store's secrets and let the legacy
        // attribute migration consume its preferences.
        let defaults: UserDefaults
        var serviceSuffix = ""
        switch launch.storeMode {
        case .temporary, .sample:
            defaults = isolatedDefaults()
        case .persistent:
            defaults = .standard
        case .directory(let directory):
            defaults = directoryDefaults(directory)
            serviceSuffix = ":" + directory.standardizedFileURL.path
        }

        let storage: SecretStorageChoice
        if launch.isIsolated {
            storage = SecretStorageChoice(
                secrets: InMemorySecretStore(), tokens: InMemorySecretStore(), status: .temporary(.isolatedRun))
        } else {
            storage = chooseSecretStorage(serviceSuffix: serviceSuffix)
            if case .temporary = storage.status {
                log.error("No Keychain is usable, secrets are kept in memory for this run")
            }
        }

        let (container, recordStatus) = openRecords(launch.storeMode)
        if recordStatus.isUnavailable {
            log.error("Store could not be opened, the window shows the reason")
        }

        let ssh = SSHSetup.live(launch: launch)
        let environment = AppEnvironment(
            container: container,
            secretStore: storage.secrets,
            tokenStore: storage.tokens,
            secretStatus: storage.status,
            secretMigrations: storage.migrations,
            recordStatus: recordStatus,
            defaults: defaults,
            transport: ssh.transport,
            sshStateDirectory: ssh.stateDirectory,
            notifier: transferNotifier(for: launch),
            launch: launch,
            routing: RouteSetup.controller(launch: launch)
        )
        environment.sessions.engine.observe(MacSystemEvents())
        return environment
    }

    /// A sample or temporary run posts no system notifications.
    static func transferNotifier(for launch: LaunchOptions) -> any TransferNotifier {
        launch.isIsolated ? SilentTransferNotifier() : SystemTransferNotifier()
    }

    /// The store of `mode`. The default store refuses a migration while another instance of the app
    /// runs; a store directory relies on the check for processes that have its files open.
    static func openRecords(
        _ mode: LaunchOptions.StoreMode,
        otherInstanceRunning: @escaping () -> Bool = StoreAvailability.otherInstanceRunning,
        open: (URL, () -> Bool) throws -> ModelContainer = { try makeStoreContainer(directory: $0, otherInstanceRunning: $1) }
    ) -> (ModelContainer, RecordStorageStatus) {
        var directory: URL?
        do {
            switch mode {
            case .temporary, .sample:
                return (try makeStoreContainer(inMemory: true), .temporary)
            case .persistent:
                let url = try defaultStoreDirectory()
                directory = url
                return (try open(url, otherInstanceRunning), .persistent(url.appendingPathComponent(storeFileName)))
            case .directory(let url):
                directory = url
                return (try open(url, { false }), .persistent(url.appendingPathComponent(storeFileName)))
            }
        } catch {
            // An in-memory container only fails when the schema itself is invalid.
            let empty = try! makeStoreContainer(inMemory: true)
            if error as? StoreOpenError == .inUseByAnotherProcess, let directory {
                return (empty, .inUse(directory.appendingPathComponent(storeFileName)))
            }
            return (empty, .openFailed(directory))
        }
    }

    /// Work that runs once after launch: sample data, orphan secret cleanup, the move of legacy
    /// record attributes into the store, first load.
    /// Every caller awaits the same run.
    public func start() async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { await runStart() }
        startTask = task
        await task.value
    }

    private var startTask: Task<Void, Never>?
    /// Set once the hosts of `--termos-open` were opened, so later windows do not open them again.
    var openedLaunchHosts = false

    private func runStart() async {
        // Nothing runs on the empty in-memory store of a run whose store file is not open.
        guard !recordStatus.isUnavailable else { return }
        if launch.storeMode == .sample {
            await SampleData.seed(into: self)
        }
        if let seedFile = launch.seedFile {
            await SeedFile.seed(from: seedFile, into: self)
        }
        await moveLoginKeychainSecrets()
        if secretStatus.isPersistent, case .persistent = recordStatus {
            // Before reconciliation: an interrupted run leaves staged items that only the
            // migration may finish or discard.
            if (try? await credentialMigration.isNeeded()) == true {
                _ = try? await credentialMigration.run()
            }
            _ = try? await keys.reconcileOrphanSecrets()
        }
        await LegacyDecorationsMigration.run(defaults: defaults, hosts: hosts, folders: folders)
        await library.reload()
        routing.start()
        #if DEBUG
        if launch.routesDemo == .on { await routing.turnOn(prompt: "") }
        #endif
        sessions.startForwards(restoreAtLaunch: settings.restoreForwardsAtLaunch)
        if launch.isIsolated, let port = launch.aiPort {
            if let token = launch.aiToken, !token.isEmpty { try? aiTokens.replace(with: token) }
            settings.aiPort = port
            settings.aiEnabled = true
        }
        await aiAccess.start()
    }

    /// Moves secrets of earlier runs from the login Keychain to the data protection Keychain.
    /// Each item is read once, so the system may ask the user for access. It runs off the main
    /// thread and finishes before records load, so no secret is missing while it moves.
    private func moveLoginKeychainSecrets() async {
        let migrations = secretMigrations
        guard !migrations.isEmpty else { return }
        let reports = await Task.detached(priority: .utility) { migrations.map { $0.run() } }.value
        let log = AppLog(category: .app).logger
        for report in reports where report.moved + report.denied + report.failed > 0 {
            log.info("Login Keychain move: \(report.moved) moved, \(report.denied) denied, \(report.failed) failed")
        }
    }

    /// The first Keychain that works, in order: data protection, login, memory.
    /// Probing lists attributes only, so it leaves no item behind and never asks for access.
    static func chooseSecretStorage(
        serviceSuffix: String,
        dataProtection: (String) -> any SecretStore = { KeychainSecretStore(service: $0) },
        login: (String) -> any SecretStore = { LoginKeychainSecretStore(service: $0) }
    ) -> SecretStorageChoice {
        let protectedSecrets = dataProtection("com.termos.app.secrets" + serviceSuffix)
        let protectedTokens = dataProtection("com.termos.app.ai" + serviceSuffix)
        let loginSecrets = login("com.termos.app.login.secrets" + serviceSuffix)
        let loginTokens = login("com.termos.app.login.ai" + serviceSuffix)
        let protectedState = SecretStoreProbe.run(protectedSecrets)
        if protectedState == .available {
            return SecretStorageChoice(
                secrets: protectedSecrets, tokens: protectedTokens, status: .keychain,
                migrations: [
                    SecretMigration(from: loginSecrets, to: protectedSecrets),
                    SecretMigration(from: loginTokens, to: protectedTokens),
                ])
        }
        let loginState = SecretStoreProbe.run(loginSecrets)
        if loginState == .available {
            return SecretStorageChoice(secrets: loginSecrets, tokens: loginTokens, status: .loginKeychain)
        }
        let reason: TemporarySecretsReason = protectedState == .failed || loginState == .failed
            ? .keychainFailed : .keychainUnavailable
        return SecretStorageChoice(
            secrets: InMemorySecretStore(), tokens: InMemorySecretStore(), status: .temporary(reason))
    }

    /// A suite named by an absolute path is stored at that path plus `.plist`.
    static func directoryDefaults(_ directory: URL) -> UserDefaults {
        let path = directory.appendingPathComponent("Preferences").path
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return UserDefaults(suiteName: path) ?? .standard
    }

    static func isolatedDefaults() -> UserDefaults {
        let suite = "com.termos.app.isolated"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

extension EnvironmentValues {
    @Entry public var appEnvironment: AppEnvironment? = nil
}
