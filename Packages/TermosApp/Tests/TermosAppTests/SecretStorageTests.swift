import Foundation
import TermosStore
import Testing

@testable import TermosApp

/// A store that answers as scripted and counts the calls that could change or expose a secret.
final class ScriptedSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let inner = InMemorySecretStore()
    private var listing: Result<Set<UUID>, StoreError>?
    private var saveFailure: StoreError?
    private var loadFailure: StoreError?
    private var saves = 0
    private var deletes = 0
    private var loads = 0
    private var lists = 0

    init(listing: Result<Set<UUID>, StoreError>? = nil, saveFailure: StoreError? = nil) {
        self.listing = listing
        self.saveFailure = saveFailure
    }

    var saveCount: Int { lock.withLock { saves } }
    var deleteCount: Int { lock.withLock { deletes } }
    var loadCount: Int { lock.withLock { loads } }
    var listCount: Int { lock.withLock { lists } }
    var storedCount: Int { (try? inner.listReferences().count) ?? -1 }

    func failLoads(with error: StoreError?) {
        lock.withLock { loadFailure = error }
    }

    @discardableResult
    func save(_ secret: String, ref: UUID) throws -> UUID {
        let failure = lock.withLock { () -> StoreError? in
            saves += 1
            return saveFailure
        }
        if let failure { throw failure }
        return try inner.save(secret, ref: ref)
    }

    func load(_ ref: UUID) throws -> String? {
        let failure = lock.withLock { () -> StoreError? in
            loads += 1
            return loadFailure
        }
        if let failure { throw failure }
        return try inner.load(ref)
    }

    func delete(_ ref: UUID) throws {
        lock.withLock { deletes += 1 }
        try inner.delete(ref)
    }

    func listReferences() throws -> Set<UUID> {
        let scripted = lock.withLock { () -> Result<Set<UUID>, StoreError>? in
            lists += 1
            return listing
        }
        if let scripted { return try scripted.get() }
        return try inner.listReferences()
    }

    func creationDate(of ref: UUID) throws -> Date? { try inner.creationDate(of: ref) }
}

@MainActor
@Suite("Secret storage", .serialized, .removesDefaultsSuites)
struct SecretStorageTests {
    private struct Services {
        var dataProtection: [String] = []
        var login: [String] = []
    }

    private func choose(
        suffix: String = "",
        dataProtection: ScriptedSecretStore,
        login: ScriptedSecretStore
    ) -> (SecretStorageChoice, Services) {
        var services = Services()
        let choice = AppEnvironment.chooseSecretStorage(
            serviceSuffix: suffix,
            dataProtection: { services.dataProtection.append($0); return dataProtection },
            login: { services.login.append($0); return login })
        return (choice, services)
    }

    private let works = Result<Set<UUID>, StoreError>.success([])
    private let noEntitlement = Result<Set<UUID>, StoreError>.failure(.secretStoreUnavailable)
    private let broken = Result<Set<UUID>, StoreError>.failure(.secretListFailed)

    @Test func dataProtectionKeychainComesFirst() {
        let protected = ScriptedSecretStore(listing: works)
        let login = ScriptedSecretStore(listing: works)
        let (choice, _) = choose(dataProtection: protected, login: login)
        #expect(choice.status == .keychain)
        #expect(choice.secrets as AnyObject === protected)
        #expect(choice.migrations.count == 2)
        #expect(login.listCount == 0)
    }

    @Test func loginKeychainIsUsedWhenTheDataProtectionOneIsNot() {
        let login = ScriptedSecretStore(listing: works)
        let (choice, _) = choose(dataProtection: ScriptedSecretStore(listing: noEntitlement), login: login)
        #expect(choice.status == .loginKeychain)
        #expect(choice.secrets as AnyObject === login)
        #expect(choice.migrations.isEmpty)
    }

    @Test func aFailingDataProtectionKeychainFallsBackToTheLoginKeychain() {
        let (choice, _) = choose(dataProtection: ScriptedSecretStore(listing: broken), login: ScriptedSecretStore(listing: works))
        #expect(choice.status == .loginKeychain)
    }

    @Test func memoryIsTheLastResort() {
        let (unusable, _) = choose(dataProtection: ScriptedSecretStore(listing: noEntitlement), login: ScriptedSecretStore(listing: noEntitlement))
        #expect(unusable.status == .temporary(.keychainUnavailable))
        #expect(unusable.secrets is InMemorySecretStore)
        #expect(unusable.tokens is InMemorySecretStore)
        let (failed, _) = choose(dataProtection: ScriptedSecretStore(listing: noEntitlement), login: ScriptedSecretStore(listing: broken))
        #expect(failed.status == .temporary(.keychainFailed))
        let (bothFailed, _) = choose(dataProtection: ScriptedSecretStore(listing: broken), login: ScriptedSecretStore(listing: broken))
        #expect(bothFailed.status == .temporary(.keychainFailed))
    }

    @Test func aDeniedListingDoesNotCountAsAnUsableKeychain() {
        let denied = Result<Set<UUID>, StoreError>.failure(.secretAccessDenied)
        let (choice, _) = choose(dataProtection: ScriptedSecretStore(listing: noEntitlement), login: ScriptedSecretStore(listing: denied))
        #expect(choice.status == .temporary(.keychainFailed))
    }

    @Test func selectionNeverReadsASecretAndRemovesItsProbeItems() {
        let protected = ScriptedSecretStore(listing: noEntitlement)
        let login = ScriptedSecretStore(listing: works)
        _ = choose(dataProtection: protected, login: login)
        for store in [protected, login] {
            #expect(store.loadCount == 0)
            #expect(store.saveCount == store.deleteCount)
            #expect(store.storedCount == 0)
        }
    }

    @Test func aMissingEntitlementThatOnlySavingRevealsFallsBackToTheLoginKeychain() {
        let protected = ScriptedSecretStore(listing: works, saveFailure: .secretStoreUnavailable)
        let (choice, _) = choose(dataProtection: protected, login: ScriptedSecretStore(listing: works))
        #expect(choice.status == .loginKeychain)
    }

    @Test func servicesOfTheTwoKeychainsAreSeparate() {
        let (_, services) = choose(
            suffix: ":/tmp/store", dataProtection: ScriptedSecretStore(listing: works), login: ScriptedSecretStore(listing: works))
        #expect(Set(services.dataProtection).isDisjoint(with: services.login))
        #expect(services.dataProtection == ["com.termos.app.secrets:/tmp/store", "com.termos.app.ai:/tmp/store"])
        #expect(services.login == ["com.termos.app.login.secrets:/tmp/store", "com.termos.app.login.ai:/tmp/store"])
    }

    @Test func statusKnowsWhatSurvivesARestart() {
        #expect(SecretStorageStatus.keychain.isPersistent)
        #expect(SecretStorageStatus.loginKeychain.isPersistent)
        #expect(!SecretStorageStatus.temporary(.keychainUnavailable).isPersistent)
        #expect(!SecretStorageStatus.temporary(.isolatedRun).isPersistent)
    }

    @Test func startMovesSecretsOfTheLoginKeychain() async throws {
        let login = InMemorySecretStore()
        let protected = InMemorySecretStore()
        let ref = UUID()
        try login.save("old", ref: ref)
        let environment = try AppEnvironment.inMemory(
            defaults: makeDefaults(), secretMigrations: [SecretMigration(from: login, to: protected)],
            authenticator: FakeAuthenticator(), sleeper: GateSleeper())
        await environment.start()
        #expect(try login.listReferences().isEmpty)
        #expect(try protected.load(ref) == "old")
    }

    @Test func startLeavesADeniedSecretInTheLoginKeychain() async throws {
        let login = ScriptedSecretStore()
        let protected = InMemorySecretStore()
        let ref = UUID()
        try login.save("old", ref: ref)
        login.failLoads(with: .secretAccessDenied)
        let environment = try AppEnvironment.inMemory(
            defaults: makeDefaults(), secretMigrations: [SecretMigration(from: login, to: protected)],
            authenticator: FakeAuthenticator(), sleeper: GateSleeper())
        await environment.start()
        #expect(login.deleteCount == 0)
        #expect(try protected.listReferences().isEmpty)
        login.failLoads(with: nil)
        #expect(try login.load(ref) == "old")
    }
}
