import Foundation
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

/// Answers owner authentication with a fixed result and counts the requests.
final class FakeAuthenticator: OwnerAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    private var _result: OwnerAuthenticationError?
    private var _requests = 0

    init(failing error: OwnerAuthenticationError? = nil) {
        _result = error
    }

    var requests: Int { lock.withLock { _requests } }

    func fail(with error: OwnerAuthenticationError?) {
        lock.withLock { _result = error }
    }

    func authenticate(reason: String) async throws(OwnerAuthenticationError) {
        let error: OwnerAuthenticationError? = lock.withLock {
            _requests += 1
            return _result
        }
        if let error { throw error }
    }
}

@MainActor
final class FakePasteboard: Pasteboard {
    private(set) var contents: String?
    private(set) var changeCount = 0

    func write(_ string: String) {
        contents = string
        changeCount += 1
    }

    func clear() {
        contents = nil
        changeCount += 1
    }

    /// Another app writes to the pasteboard.
    func simulateExternalCopy(_ string: String) {
        write(string)
    }
}

/// A sleeper whose sleeps end only when the test releases them.
actor GateSleeper: Sleeper {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var requested: [Duration] = []

    func sleep(for duration: Duration) async throws {
        requested.append(duration)
        await withCheckedContinuation { waiters.append($0) }
    }

    var pending: Int { waiters.count }

    func releaseAll() {
        let current = waiters
        waiters.removeAll()
        for waiter in current { waiter.resume() }
    }
}

/// Lets queued main actor tasks run until `condition` holds or the attempts run out.
@MainActor
func settle(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

/// Defaults suites made during one test, removed when the test ends so no preference
/// files stay behind in ~/Library/Preferences.
final class DefaultsSuites: @unchecked Sendable {
    @TaskLocal static var current: DefaultsSuites?

    private let lock = NSLock()
    private var directories: [URL] = []

    /// A suite named by an absolute path is stored at that path plus `.plist`, so test defaults
    /// stay in the workspace instead of `~/Library/Preferences`.
    func makeSuite() -> UserDefaults {
        guard let directory = try? workspaceTempDirectory() else { preconditionFailure("No temporary directory for defaults") }
        lock.withLock { directories.append(directory) }
        let path = directory.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: path) else { preconditionFailure("Cannot open defaults at \(path)") }
        return defaults
    }

    func removeAll() {
        for directory in lock.withLock({ directories }) {
            let path = directory.appendingPathComponent("defaults").path
            UserDefaults(suiteName: path)?.removePersistentDomain(forName: path)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

struct RemovesDefaultsSuites: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else {
            try await function()
            return
        }
        let suites = DefaultsSuites()
        defer { suites.removeAll() }
        try await DefaultsSuites.$current.withValue(suites) {
            try await function()
        }
    }
}

extension Trait where Self == RemovesDefaultsSuites {
    static var removesDefaultsSuites: Self { RemovesDefaultsSuites() }
}

func makeDefaults() -> UserDefaults {
    guard let suites = DefaultsSuites.current else { preconditionFailure("Tests that make defaults need the .removesDefaultsSuites trait") }
    return suites.makeSuite()
}

@MainActor
func makeEnvironment(
    authenticator: FakeAuthenticator = FakeAuthenticator(),
    pasteboard: FakePasteboard = FakePasteboard(),
    sleeper: any Sleeper = GateSleeper(),
    transport: any SSHTransport = UnavailableTransport(),
    notifier: any TransferNotifier = SilentTransferNotifier()
) async throws -> AppEnvironment {
    let environment = try AppEnvironment.inMemory(
        defaults: makeDefaults(),
        authenticator: authenticator,
        pasteboard: pasteboard,
        sleeper: sleeper,
        transport: transport,
        notifier: notifier
    )
    await environment.start()
    return environment
}

@MainActor
@discardableResult
func addHost(
    _ environment: AppEnvironment,
    label: String,
    hostname: String = "10.0.0.1",
    folder: UUID? = nil,
    username: String = "",
    authMethod: HostAuthMethod = .ask,
    password: String? = nil,
    key: UUID? = nil,
    jumpHost: UUID? = nil
) async throws -> HostSnapshot {
    let host = try await environment.hosts.create(NewHost(
        label: label, hostname: hostname, port: 22, folderID: folder, username: username,
        authMethod: key == nil ? authMethod : .key, keyID: key, password: password, jumpHostID: jumpHost
    ))
    await environment.library.reload()
    return host
}

@MainActor
@discardableResult
func addFolder(_ environment: AppEnvironment, name: String, kind: FolderKind = .hosts) async throws -> FolderSnapshot {
    let folder = try await environment.folders.create(NewFolder(name: name, symbol: "folder.fill", kind: kind))
    await environment.library.reload()
    return folder
}

@MainActor
@discardableResult
func addKey(_ environment: AppEnvironment, name: String, passphrase: String? = nil) async throws -> KeySnapshot {
    let key = try await environment.keys.create(NewKey(
        name: name,
        privateKey: PrivateKeyInput(
            text: "-----BEGIN OPENSSH PRIVATE KEY-----\ntest-\(name)\n-----END OPENSSH PRIVATE KEY-----\n",
            keyInfo: ImportedKey(isEncrypted: passphrase != nil, keyType: "ED25519", fingerprint: "SHA256:test-\(name)")),
        passphrase: passphrase
    ))
    await environment.library.reload()
    return key
}

/// A directory under .agents/temp for files the tests create.
func workspaceTempDirectory() throws -> URL {
    let packageDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let workspace = packageDir.deletingLastPathComponent().deletingLastPathComponent()
    let base: URL
    if FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".agents").path) {
        base = workspace.appendingPathComponent(".agents/temp/termos-app-tests", isDirectory: true)
    } else {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("termos-app-tests", isDirectory: true)
    }
    let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Generates a private key with ssh-keygen and returns its text.
func generateKey(passphrase: String = "") throws -> String {
    let directory = try workspaceTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = ["-q", "-t", "ed25519", "-N", passphrase, "-f", "key", "-C", "test"]
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return try String(contentsOf: directory.appendingPathComponent("key"), encoding: .utf8)
}

/// A transport whose connections never finish, so sessions stay in the connecting state.
struct HangingTransport: SSHTransport {
    func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

/// Polls `condition` on the main actor for up to two seconds.
@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
