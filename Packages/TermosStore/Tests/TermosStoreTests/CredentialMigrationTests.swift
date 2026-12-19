import Foundation
import SwiftData
import Testing

@testable import TermosStore

private func uuid(_ prefix: String, _ index: Int) -> UUID {
    UUID(uuidString: "\(prefix)0000000-0000-0000-0000-00000000000\(index)")!
}

/// A copy of the version 3 store file in a new directory. The file was written by the code of
/// schema version 3. Identities: 1 deploy (key with passphrase, hosts api and web), 2 admin
/// (password, hosts db and nas), 3 spare (password, no host), 4 asker (password without a saved
/// password, host asker), 5 agent (host agent-host), 6 old-agent (no host), 7 unused-key (key, no
/// host), 8 lost (password whose Keychain item is missing, host lost-host). Host plain has no
/// identity and the user pi; nas overrides the user with root, web with www.
private func copyVersion3Store() throws -> URL {
    let source = try #require(Bundle.module.url(forResource: "Fixtures/store-v3/Termos", withExtension: "store"))
    let directory = try workspaceTempDirectory()
        .appendingPathComponent("store-v3-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(storeFileName))
    return directory
}

private let keyText = "-----BEGIN OPENSSH PRIVATE KEY-----\ndeploy\n-----END OPENSSH PRIVATE KEY-----\n"
private let unusedKeyText = "-----BEGIN OPENSSH PRIVATE KEY-----\nunused\n-----END OPENSSH PRIVATE KEY-----\n"

/// The Keychain items of the fixture. The item of identity 8 is missing on purpose.
private func fixtureSecrets() -> [UUID: String] {
    [
        uuid("A", 1): keyText,
        uuid("B", 1): "deploy-phrase",
        uuid("A", 2): "admin-pw",
        uuid("A", 3): "spare-pw",
        uuid("A", 7): unusedKeyText,
    ]
}

/// Every value the store must still hold after a finished migration, once each.
private let expectedValues = [keyText, "deploy-phrase", unusedKeyText, "spare-pw", "admin-pw", "admin-pw"].sorted()

private struct Rig {
    let directory: URL
    let store: StoreFixture
    let backing: InMemorySecretStore

    init(secrets: (InMemorySecretStore) -> any SecretStore = { $0 }) throws {
        directory = try copyVersion3Store()
        backing = InMemorySecretStore(fixtureSecrets())
        store = try StoreFixture(container: makeStoreContainer(directory: directory), secrets: secrets(backing))
    }

    func migration(checkpoint: @escaping @Sendable (CredentialMigration.Checkpoint) throws -> Void = { _ in }) -> CredentialMigration {
        CredentialMigration(container: store.container, secretStore: store.secrets, checkpoint: checkpoint)
    }

    func storedValues() throws -> [String] {
        try backing.listReferences().compactMap { try backing.load($0) }.sorted()
    }

    func host(_ index: Int) async throws -> HostSnapshot {
        try await store.hosts.get(uuid("3", index))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// Checks the state every finished migration of the fixture must reach.
private func expectFinished(_ rig: Rig) async throws {
    let methods: [HostAuthMethod] = [.key, .password, .password, .ask, .password, .agent, .password, .key]
    let users = ["deploy", "admin", "root", "pi", "asker", "ops", "lost", "www"]
    for index in 0..<8 {
        let host = try await rig.host(index)
        #expect(host.authMethod == methods[index], "host \(index)")
        #expect(host.username == users[index], "host \(index)")
    }
    #expect(try await rig.host(0).keyID == uuid("1", 1))
    #expect(try await rig.host(7).keyID == uuid("1", 1))
    #expect(try await rig.store.hosts.password(for: uuid("3", 1)) == "admin-pw")
    #expect(try await rig.store.hosts.password(for: uuid("3", 2)) == "admin-pw")
    #expect(try await rig.store.hosts.password(for: uuid("3", 4)) == nil)
    #expect(try await rig.store.hosts.password(for: uuid("3", 6)) == nil)
    #expect(try await rig.store.hosts.connectionSecrets(for: uuid("3", 7)).passphrase == "deploy-phrase")
    #expect(try await rig.store.keys.list().map(\.name) == ["deploy", "unused-key"])
    let saved = try await rig.store.savedPasswords.list()
    #expect(saved.map(\.name) == ["spare"])
    #expect(try await rig.store.savedPasswords.password(for: uuid("1", 3)) == "spare-pw")

    let context = ModelContext(rig.store.container)
    let identities = try context.fetch(FetchDescriptor<Identity>())
    #expect(Set(identities.map(\.id)) == [uuid("1", 1), uuid("1", 7)])
    let hosts = try context.fetch(FetchDescriptor<TermosStore.Host>())
    #expect(hosts.allSatisfy { $0.authMethodRaw != nil })
    let refs = Set(hosts.compactMap(\.passwordRef))
    #expect(refs.count == 2)
    #expect(refs.isDisjoint(with: [uuid("A", 2)]))
    #expect(try await rig.migration().isNeeded() == false)

    _ = try await rig.store.keys.reconcileOrphanSecrets(gracePeriod: -1)
    #expect(try rig.storedValues() == expectedValues)
}

@Test func theSchemaStepAloneKeepsEveryLoginReadable() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let db = try await rig.host(1)
    #expect(db.authMethod == .password)
    #expect(db.username == "admin")
    #expect(db.hasPassword)
    #expect(try await rig.store.hosts.connectionSecrets(for: db.id).password == "admin-pw")
    #expect(try await rig.host(2).username == "root")
    #expect(try await rig.host(3).authMethod == .ask)
    #expect(try await rig.host(5).authMethod == .agent)
    #expect(try await rig.host(5).username == "ops")
    #expect(try await rig.migration().isNeeded())
}

@Test func aFullRunMovesEveryLoginToItsHost() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let report = try await rig.migration().run()
    #expect(report == CredentialMigration.Report(
        migratedHosts: 8, keptPasswords: 1, removedIdentities: 5, denied: 0, failed: 0))
    try await expectFinished(rig)
    #expect(try await rig.migration().run() == CredentialMigration.Report())
}

@Test(arguments: CredentialMigration.Checkpoint.allCases)
func aRunStoppedAtAnyPointIsFinishedByTheNextOne(_ stop: CredentialMigration.Checkpoint) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    await #expect(throws: CredentialMigration.Interrupted.self) {
        try await rig.migration { if $0 == stop { throw CredentialMigration.Interrupted() } }.run()
    }
    // Whatever was interrupted, both hosts of admin still read the password.
    #expect(try await rig.store.hosts.password(for: uuid("3", 1)) == "admin-pw")
    #expect(try await rig.store.hosts.password(for: uuid("3", 2)) == "admin-pw")
    _ = try await rig.migration().run()
    try await expectFinished(rig)
}

@Test func aFailedKeychainWriteLeavesTheHostForTheNextRun() async throws {
    let rig = try Rig { ScriptedSecretStore(backing: $0, failSaves: [1]) }
    defer { rig.remove() }
    let report = try await rig.migration().run()
    #expect(report.failed == 1)
    #expect(report.migratedHosts == 7)
    #expect(try await rig.store.hosts.password(for: uuid("3", 1)) == "admin-pw")
    #expect(try await rig.store.hosts.password(for: uuid("3", 2)) == "admin-pw")
    #expect(try rig.backing.load(uuid("A", 2)) == "admin-pw")
    #expect(try await rig.migration().run().isComplete)
    try await expectFinished(rig)
}

@Test func aCopyThatReadsBackWrongIsRemovedAndRetried() async throws {
    let rig = try Rig { ScriptedSecretStore(backing: $0, corruptSaves: [1]) }
    defer { rig.remove() }
    let report = try await rig.migration().run()
    #expect(report.failed == 1)
    #expect(try rig.storedValues().filter { $0 == "garbage" }.isEmpty)
    #expect(try await rig.migration().run().isComplete)
    try await expectFinished(rig)
}

@Test func aDeniedReadLeavesTheLoginWhereItIs() async throws {
    let scripted = Locked<ScriptedSecretStore?>(nil)
    let rig = try Rig { backing in
        let store = ScriptedSecretStore(backing: backing, deniedLoads: [uuid("A", 2)])
        scripted.set(store)
        return store
    }
    defer { rig.remove() }
    let report = try await rig.migration().run()
    #expect(report.denied == 2)
    #expect(report.migratedHosts == 6)
    let db = try await rig.host(1)
    #expect(db.authMethod == .password)
    #expect(db.username == "admin")
    #expect(db.hasPassword)
    #expect(try rig.backing.load(uuid("A", 2)) == "admin-pw")
    let context = ModelContext(rig.store.container)
    #expect(try context.fetch(FetchDescriptor<Identity>()).contains { $0.id == uuid("1", 2) })

    scripted.value?.allowEverything()
    #expect(try await rig.migration().run().isComplete)
    try await expectFinished(rig)
}

@Test func aFailedDeleteOfAnOldItemIsLeftToReconciliation() async throws {
    let rig = try Rig { ScriptedSecretStore(backing: $0, failDeletes: true) }
    defer { rig.remove() }
    let report = try await rig.migration().run()
    #expect(report.migratedHosts == 8)
    // The items of admin and of lost, whose item was already missing.
    #expect(report.failed == 2)
    #expect(try rig.backing.load(uuid("A", 2)) == "admin-pw")
    let context = ModelContext(rig.store.container)
    let ledger = try context.fetch(FetchDescriptor<SecretLedgerEntry>())
    #expect(ledger.contains { $0.ref == uuid("A", 2) && $0.state == .retired })
    let clean = LiveKeyRepository(container: rig.store.container, secretStore: rig.backing)
    _ = try await clean.reconcileOrphanSecrets(gracePeriod: -1)
    #expect(try rig.storedValues() == expectedValues)
}

@Test func editingAHostBeforeTheMigrationCopiesItsPasswordFirst() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    var edit = HostEdit(try await rig.host(1))
    edit.label = "db-renamed"
    let edited = try await rig.store.hosts.update(uuid("3", 1), edit)
    #expect(edited.label == "db-renamed")
    #expect(edited.authMethod == .password)
    #expect(try await rig.store.hosts.password(for: uuid("3", 1)) == "admin-pw")
    #expect(try await rig.store.hosts.password(for: uuid("3", 2)) == "admin-pw")
    #expect(try rig.backing.load(uuid("A", 2)) == "admin-pw")

    var lost = HostEdit(try await rig.host(6))
    lost.label = "lost-renamed"
    await #expect(throws: StoreError.secretMissing) { try await rig.store.hosts.update(uuid("3", 6), lost) }

    #expect(try await rig.migration().run().isComplete)
    #expect(try await rig.host(1).label == "db-renamed")
    _ = try await rig.store.keys.reconcileOrphanSecrets(gracePeriod: -1)
    #expect(try rig.storedValues() == expectedValues)
}

@Test func theStoreFileIsCopiedOnceBeforeTheSchemaStep() throws {
    let directory = try copyVersion3Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    _ = try makeStoreContainer(directory: directory)
    let backup = try #require(StoreBackup.existingBackup(for: storeURL, major: 3))
    let container = try ModelContainer(
        for: Schema(versionedSchema: TermosStoreSchemaV3.self),
        configurations: [ModelConfiguration(url: backup, cloudKitDatabase: .none)])
    let identities = try ModelContext(container).fetch(FetchDescriptor<TermosStoreSchemaV3.Identity>())
    #expect(identities.count == 8)
    _ = try makeStoreContainer(directory: directory)
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(names.filter { $0.hasPrefix("Termos-backup") && $0.hasSuffix(".store") }.count == 1)
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

/// A secret store over `backing` that fails chosen calls: the n-th save (counted from 1), a save
/// whose item reads back changed, reads of chosen items, and every delete.
final class ScriptedSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let backing: InMemorySecretStore
    private var failSaves: Set<Int>
    private var corruptSaves: Set<Int>
    private var deniedLoads: Set<UUID>
    private var failDeletes: Bool
    private var saves = 0

    init(
        backing: InMemorySecretStore, failSaves: Set<Int> = [], corruptSaves: Set<Int> = [],
        deniedLoads: Set<UUID> = [], failDeletes: Bool = false
    ) {
        self.backing = backing
        self.failSaves = failSaves
        self.corruptSaves = corruptSaves
        self.deniedLoads = deniedLoads
        self.failDeletes = failDeletes
    }

    func allowEverything() {
        lock.withLock {
            failSaves = []
            corruptSaves = []
            deniedLoads = []
            failDeletes = false
        }
    }

    func save(_ secret: String, ref: UUID) throws -> UUID {
        let (fail, corrupt): (Bool, Bool) = lock.withLock {
            saves += 1
            return (failSaves.contains(saves), corruptSaves.contains(saves))
        }
        if fail { throw StoreError.secretWriteFailed }
        return try backing.save(corrupt ? "garbage" : secret, ref: ref)
    }

    func load(_ ref: UUID) throws -> String? {
        if lock.withLock({ deniedLoads.contains(ref) }) { throw StoreError.secretAccessDenied }
        return try backing.load(ref)
    }

    func delete(_ ref: UUID) throws {
        if lock.withLock({ failDeletes }) { throw StoreError.secretDeleteFailed }
        try backing.delete(ref)
    }

    func listReferences() throws -> Set<UUID> { try backing.listReferences() }
    func creationDate(of ref: UUID) throws -> Date? { try backing.creationDate(of: ref) }
}
