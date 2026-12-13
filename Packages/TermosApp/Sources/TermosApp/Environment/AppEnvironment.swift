import Foundation
import os
import SwiftData
import SwiftUI
import TermosCore
import TermosSession
import TermosSSH
import TermosStore

/// Where saved passwords and keys are kept for this run.
public enum SecretStorageStatus: Sendable, Equatable {
    /// The data protection Keychain of this Mac.
    case keychain
    /// Secrets are held in memory and lost when the app quits.
    case temporary(TemporarySecretsReason)
}

public enum TemporarySecretsReason: Sendable, Equatable {
    /// The build has no Keychain entitlement, as ad hoc signed builds.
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
    /// The store file could not be opened; records are held in memory.
    case openFailed
}

/// Every long-lived dependency of the app, created once in the app target and passed down.
@MainActor
public final class AppEnvironment {
    public let folders: any FolderRepository
    public let hosts: any HostRepository
    public let identities: any IdentityRepository
    public let forwards: any ForwardRepository
    public let secretStatus: SecretStorageStatus
    public let recordStatus: RecordStorageStatus
    public let settings: AppSettings
    public let library: Library
    /// Terminal tabs and forwards of every window, on one SSH engine.
    public let sessions: SessionCenter
    public let quit = QuitCoordinator()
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

    public init(
        container: ModelContainer,
        secretStore: any SecretStore,
        tokenStore: any SecretStore,
        secretStatus: SecretStorageStatus,
        recordStatus: RecordStorageStatus,
        defaults: UserDefaults,
        transport: any SSHTransport = UnavailableTransport(),
        sshStateDirectory: URL? = nil,
        notifier: any TransferNotifier = SilentTransferNotifier(),
        authenticator: any OwnerAuthenticator = DeviceOwnerAuthenticator(),
        pasteboard: any Pasteboard = SystemPasteboard(),
        sleeper: any Sleeper = TaskSleeper(),
        launch: LaunchOptions = LaunchOptions()
    ) {
        folders = LiveFolderRepository(container: container, secretStore: secretStore)
        hosts = LiveHostRepository(container: container, secretStore: secretStore)
        identities = LiveIdentityRepository(container: container, secretStore: secretStore)
        forwards = LiveForwardRepository(container: container, secretStore: secretStore)
        self.secretStatus = secretStatus
        self.recordStatus = recordStatus
        settings = AppSettings(defaults: defaults)
        self.defaults = defaults
        library = Library(folders: folders, hosts: hosts, identities: identities, forwards: forwards)
        if let language = launch.language { settings.language = language }
        let engine = SessionEngine(
            transport: transport,
            resolver: StoreRouteResolver(hosts: hosts, identities: identities),
            saver: StoreSecretSaver(identities: identities),
            hosts: hosts,
            forwardRepository: forwards,
            messages: SessionMarkers.messages(settings.localizer))
        sessions = SessionCenter(engine: engine, settings: settings, library: library)
        self.sshStateDirectory = sshStateDirectory
        transfers = TransferCenter(engine: engine.transfers, library: library, settings: settings, notifier: notifier)
        aiTokens = AITokenStore(store: tokenStore)
        aiAccess = AIAccessCenter(
            settings: settings, library: library, sessionCenter: sessions, hosts: hosts, identities: identities,
            folders: folders, forwardRepository: forwards, tokens: aiTokens, sleeper: sleeper)
        aiAccess.preferredWindow = { [weak sessions, weak quit] in
            let windows = sessions?.windowIDs ?? []
            if let last = quit?.lastKeyWindow, windows.contains(last) { return last }
            return windows.first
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
        authenticator: any OwnerAuthenticator = DeviceOwnerAuthenticator(),
        pasteboard: any Pasteboard = SystemPasteboard(),
        sleeper: any Sleeper = TaskSleeper(),
        transport: any SSHTransport = UnavailableTransport(),
        notifier: any TransferNotifier = SilentTransferNotifier()
    ) throws -> AppEnvironment {
        AppEnvironment(
            container: try makeStoreContainer(inMemory: true),
            secretStore: secretStore,
            tokenStore: InMemorySecretStore(),
            secretStatus: .temporary(.isolatedRun),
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

        let secretStore: any SecretStore
        let tokenStore: any SecretStore
        let secretStatus: SecretStorageStatus
        if launch.isIsolated {
            secretStore = InMemorySecretStore()
            tokenStore = InMemorySecretStore()
            secretStatus = .temporary(.isolatedRun)
        } else {
            let keychain = KeychainSecretStore(service: "com.termos.app.secrets" + serviceSuffix)
            switch probe(keychain) {
            case .keychain:
                secretStore = keychain
                tokenStore = KeychainSecretStore(service: "com.termos.app.ai" + serviceSuffix)
                secretStatus = .keychain
            case .temporary(let reason):
                log.error("Keychain unavailable, secrets are kept in memory for this run")
                secretStore = InMemorySecretStore()
                tokenStore = InMemorySecretStore()
                secretStatus = .temporary(reason)
            }
        }

        var recordStatus: RecordStorageStatus
        var container: ModelContainer
        do {
            switch launch.storeMode {
            case .temporary, .sample:
                container = try makeStoreContainer(inMemory: true)
                recordStatus = .temporary
            case .persistent:
                let directory = try defaultStoreDirectory()
                container = try makeStoreContainer(directory: directory)
                recordStatus = .persistent(directory.appendingPathComponent(storeFileName))
            case .directory(let directory):
                container = try makeStoreContainer(directory: directory)
                recordStatus = .persistent(directory.appendingPathComponent(storeFileName))
            }
        } catch {
            log.error("Store could not be opened, records are kept in memory for this run")
            // An in-memory container only fails when the schema itself is invalid.
            container = try! makeStoreContainer(inMemory: true)
            recordStatus = .openFailed
        }

        let ssh = SSHSetup.live(launch: launch)
        let environment = AppEnvironment(
            container: container,
            secretStore: secretStore,
            tokenStore: tokenStore,
            secretStatus: secretStatus,
            recordStatus: recordStatus,
            defaults: defaults,
            transport: ssh.transport,
            sshStateDirectory: ssh.stateDirectory,
            notifier: SystemTransferNotifier(),
            launch: launch
        )
        environment.sessions.engine.observe(MacSystemEvents())
        return environment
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
        if launch.storeMode == .sample {
            await SampleData.seed(into: self)
        }
        if let seedFile = launch.seedFile {
            await SeedFile.seed(from: seedFile, into: self)
        }
        if recordStatus != .openFailed {
            if secretStatus == .keychain, case .persistent = recordStatus {
                _ = try? await identities.reconcileOrphanSecrets()
            }
            await LegacyDecorationsMigration.run(defaults: defaults, hosts: hosts, folders: folders)
        }
        await library.reload()
        sessions.startForwards(restoreAtLaunch: settings.restoreForwardsAtLaunch)
        if launch.isIsolated, let port = launch.aiPort {
            if let token = launch.aiToken, !token.isEmpty { try? aiTokens.replace(with: token) }
            settings.aiPort = port
            settings.aiEnabled = true
        }
        await aiAccess.start()
    }

    static func probe(_ store: any SecretStore) -> SecretStorageStatus {
        do {
            _ = try store.listReferences()
            return .keychain
        } catch StoreError.secretStoreUnavailable {
            return .temporary(.keychainUnavailable)
        } catch {
            return .temporary(.keychainFailed)
        }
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
