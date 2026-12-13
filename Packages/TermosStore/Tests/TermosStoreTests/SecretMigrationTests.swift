import Foundation
import Security
import Testing

@testable import TermosStore

private final class FlakyStore: SecretStore, @unchecked Sendable {
    let base = InMemorySecretStore()
    private let lock = NSLock()
    private var loadErrors: [UUID: StoreError] = [:]
    private var saveError: StoreError?
    private var corruptsSaves = false
    private var deleteError: StoreError?
    private(set) var deleted: [UUID] = []

    func failLoad(_ ref: UUID, with error: StoreError) {
        lock.lock(); loadErrors[ref] = error; lock.unlock()
    }
    func failSaves(with error: StoreError) {
        lock.lock(); saveError = error; lock.unlock()
    }
    func corruptSaves() {
        lock.lock(); corruptsSaves = true; lock.unlock()
    }
    func failDeletes(with error: StoreError) {
        lock.lock(); deleteError = error; lock.unlock()
    }
    func clearLoadErrors() {
        lock.lock(); loadErrors = [:]; lock.unlock()
    }

    @discardableResult
    func save(_ secret: String, ref: UUID) throws -> UUID {
        lock.lock()
        let error = saveError
        let corrupt = corruptsSaves
        lock.unlock()
        if let error { throw error }
        return try base.save(corrupt ? secret + "!" : secret, ref: ref)
    }

    func load(_ ref: UUID) throws -> String? {
        lock.lock()
        let error = loadErrors[ref]
        lock.unlock()
        if let error { throw error }
        return try base.load(ref)
    }

    func delete(_ ref: UUID) throws {
        lock.lock()
        let error = deleteError
        lock.unlock()
        if let error { throw error }
        deleted.append(ref)
        try base.delete(ref)
    }

    func listReferences() throws -> Set<UUID> { try base.listReferences() }
    func creationDate(of ref: UUID) throws -> Date? { try base.creationDate(of: ref) }
}

@Test func migrationMovesEveryItemAndEmptiesTheSource() throws {
    let source = InMemorySecretStore()
    let destination = InMemorySecretStore()
    let refs = (0..<3).map { _ in UUID() }
    for (index, ref) in refs.enumerated() { try source.save("secret-\(index)", ref: ref) }
    let report = SecretMigration(from: source, to: destination).run()
    #expect(report == SecretMigration.Report(moved: 3, denied: 0, failed: 0))
    #expect(report.isComplete)
    #expect(try source.listReferences().isEmpty)
    for (index, ref) in refs.enumerated() { #expect(try destination.load(ref) == "secret-\(index)") }
}

@Test func migrationOfAnEmptySourceTouchesNothing() throws {
    let source = InMemorySecretStore()
    let destination = FlakyStore()
    try destination.save("existing", ref: UUID())
    let migration = SecretMigration(from: source, to: destination)
    #expect(!migration.hasPendingItems())
    #expect(migration.run() == SecretMigration.Report())
    #expect(try destination.listReferences().count == 1)
    #expect(destination.deleted.isEmpty)
}

@Test func deniedItemStaysInTheSourceAndOthersMove() throws {
    let source = FlakyStore()
    let destination = InMemorySecretStore()
    let blocked = UUID()
    let free = UUID()
    try source.save("blocked", ref: blocked)
    try source.save("free", ref: free)
    source.failLoad(blocked, with: .secretAccessDenied)
    let report = SecretMigration(from: source, to: destination).run()
    #expect(report == SecretMigration.Report(moved: 1, denied: 1, failed: 0))
    #expect(!report.isComplete)
    #expect(try source.base.load(blocked) == "blocked")
    #expect(try destination.load(blocked) == nil)
    #expect(try destination.load(free) == "free")
    source.clearLoadErrors()
    let second = SecretMigration(from: source, to: destination).run()
    #expect(second.moved == 1 && second.isComplete)
    #expect(try destination.load(blocked) == "blocked")
}

@Test func unreadableItemIsCountedAsFailed() throws {
    let source = FlakyStore()
    let ref = UUID()
    try source.save("value", ref: ref)
    source.failLoad(ref, with: .secretReadFailed)
    let report = SecretMigration(from: source, to: InMemorySecretStore()).run()
    #expect(report == SecretMigration.Report(moved: 0, denied: 0, failed: 1))
    #expect(try source.base.load(ref) == "value")
}

@Test func failedSaveKeepsTheSource() throws {
    let source = InMemorySecretStore()
    let destination = FlakyStore()
    let ref = UUID()
    try source.save("value", ref: ref)
    destination.failSaves(with: .secretWriteFailed)
    let report = SecretMigration(from: source, to: destination).run()
    #expect(report.failed == 1 && report.moved == 0)
    #expect(try source.load(ref) == "value")
}

@Test func unverifiedCopyKeepsTheSourceAndRemovesTheBadCopy() throws {
    let source = InMemorySecretStore()
    let destination = FlakyStore()
    let ref = UUID()
    try source.save("value", ref: ref)
    destination.corruptSaves()
    let report = SecretMigration(from: source, to: destination).run()
    #expect(report.failed == 1 && report.moved == 0)
    #expect(try source.load(ref) == "value")
    #expect(try destination.base.load(ref) == nil)
}

@Test func failedSourceDeleteIsRetriedWithoutDuplicating() throws {
    let source = FlakyStore()
    let destination = InMemorySecretStore()
    let ref = UUID()
    try source.save("value", ref: ref)
    source.failDeletes(with: .secretDeleteFailed)
    let first = SecretMigration(from: source, to: destination).run()
    #expect(first.failed == 1)
    #expect(try destination.load(ref) == "value")
    #expect(try source.base.load(ref) == "value")
    let healthy = FlakyStore()
    try healthy.save("value", ref: ref)
    let second = SecretMigration(from: healthy, to: destination).run()
    #expect(second.moved == 1)
    #expect(try healthy.listReferences().isEmpty)
}

@Test func destinationValueIsNeverOverwritten() throws {
    let source = InMemorySecretStore()
    let destination = InMemorySecretStore()
    let ref = UUID()
    try source.save("old", ref: ref)
    try destination.save("new", ref: ref)
    let report = SecretMigration(from: source, to: destination).run()
    #expect(report.failed == 1 && report.moved == 0)
    #expect(try destination.load(ref) == "new")
    #expect(try source.load(ref) == "old")
}

@Test func migrationNeverWritesToTheSource() throws {
    let source = FlakyStore()
    let destination = InMemorySecretStore()
    try destination.save("only-in-destination", ref: UUID())
    source.failSaves(with: .secretWriteFailed)
    let report = SecretMigration(from: source, to: destination).run()
    #expect(report == SecretMigration.Report())
    #expect(try destination.listReferences().count == 1)
}

@Test func migrationBetweenFakeKeychainsMovesOnlyItsService() throws {
    let client = FakeKeychainClient()
    let login = LoginKeychainSecretStore(service: "com.termos.app.login.secrets", client: client)
    let protected = KeychainSecretStore(service: "com.termos.app.secrets", client: client)
    let ref = UUID()
    let bystander = UUID()
    try login.save("pw", ref: ref)
    client.seed(service: "com.termos.app.login.ai", account: bystander.uuidString, value: "token")
    let report = SecretMigration(from: login, to: protected).run()
    #expect(report.moved == 1 && report.isComplete)
    #expect(try protected.load(ref) == "pw")
    #expect(try login.listReferences().isEmpty)
    #expect(client.storedValue(service: "com.termos.app.login.ai", account: bystander.uuidString) == "token")
}

@Test func deniedKeychainReadDuringMigrationLeavesTheItem() throws {
    let client = FakeKeychainClient()
    let login = LoginKeychainSecretStore(service: "com.termos.app.login.secrets", client: client)
    let protected = InMemorySecretStore()
    let ref = UUID()
    try login.save("pw", ref: ref)
    client.answer(.copyData, with: errSecAuthFailed)
    let report = SecretMigration(from: login, to: protected).run()
    #expect(report == SecretMigration.Report(moved: 0, denied: 1, failed: 0))
    client.answer(.copyData, with: nil)
    #expect(try login.load(ref) == "pw")
}
