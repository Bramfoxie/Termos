import Foundation
import SwiftData
import Testing

@testable import TermosStore

struct StoreFixture {
    let container: ModelContainer
    let secrets: any SecretStore
    let folders: LiveFolderRepository
    let keys: LiveKeyRepository
    let savedPasswords: LiveSavedPasswordRepository
    let hosts: LiveHostRepository
    let forwards: LiveForwardRepository
    let routes: LiveNetworkRouteRepository

    init(secrets: any SecretStore = InMemorySecretStore()) throws {
        try self.init(container: makeStoreContainer(inMemory: true), secrets: secrets)
    }

    init(container: ModelContainer, secrets: any SecretStore = InMemorySecretStore()) throws {
        self.container = container
        self.secrets = secrets
        self.folders = LiveFolderRepository(container: container)
        self.keys = LiveKeyRepository(container: container, secretStore: secrets)
        self.savedPasswords = LiveSavedPasswordRepository(container: container, secretStore: secrets)
        self.hosts = LiveHostRepository(container: container, secretStore: secrets)
        self.forwards = LiveForwardRepository(container: container)
        self.routes = LiveNetworkRouteRepository(container: container)
    }
}

struct FailingSecretStore: SecretStore {
    func save(_ secret: String, ref: UUID) throws -> UUID {
        throw StoreError.secretWriteFailed
    }

    func load(_ ref: UUID) throws -> String? { nil }
    func delete(_ ref: UUID) throws {}
    func listReferences() throws -> Set<UUID> { [] }
    func creationDate(of ref: UUID) throws -> Date? { nil }
}

final class FailSecondWriteSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    private var dates: [UUID: Date] = [:]
    private var writes = 0

    func save(_ secret: String, ref: UUID) throws -> UUID {
        lock.lock()
        defer { lock.unlock() }
        writes += 1
        guard writes < 2 else { throw StoreError.secretWriteFailed }
        values[ref] = secret
        dates[ref] = Date()
        return ref
    }

    func load(_ ref: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[ref]
    }

    func delete(_ ref: UUID) throws {
        lock.lock()
        values.removeValue(forKey: ref)
        dates.removeValue(forKey: ref)
        lock.unlock()
    }

    func listReferences() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(values.keys)
    }

    func creationDate(of ref: UUID) throws -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return dates[ref]
    }
}

final class DropSecondSaveSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    private var dates: [UUID: Date] = [:]
    private var saves = 0

    func save(_ secret: String, ref: UUID) throws -> UUID {
        lock.lock()
        defer { lock.unlock() }
        saves += 1
        guard saves != 2 else { return ref }
        values[ref] = secret
        dates[ref] = Date()
        return ref
    }

    func load(_ ref: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[ref]
    }

    func delete(_ ref: UUID) throws {
        lock.lock()
        values.removeValue(forKey: ref)
        dates.removeValue(forKey: ref)
        lock.unlock()
    }

    func listReferences() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(values.keys)
    }

    func creationDate(of ref: UUID) throws -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return dates[ref]
    }
}

final class DeleteFailingSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    private var dates: [UUID: Date] = [:]

    func save(_ secret: String, ref: UUID) throws -> UUID {
        lock.lock()
        values[ref] = secret
        dates[ref] = Date()
        lock.unlock()
        return ref
    }

    func load(_ ref: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[ref]
    }

    func delete(_ ref: UUID) throws {
        throw StoreError.secretDeleteFailed
    }

    func listReferences() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(values.keys)
    }

    func creationDate(of ref: UUID) throws -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return dates[ref]
    }
}

func testKey(_ text: String = "-----BEGIN OPENSSH PRIVATE KEY-----\nkey-material\n-----END OPENSSH PRIVATE KEY-----\n",
             fingerprint: String = "SHA256:abc") -> PrivateKeyInput {
    PrivateKeyInput(text: text, keyInfo: ImportedKey(isEncrypted: false, keyType: "ED25519", fingerprint: fingerprint))
}

func workspaceTempDirectory() throws -> URL {
    let testFile = URL(fileURLWithPath: #filePath)
    let packageDir = testFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let workspace = packageDir
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let base = workspace.appendingPathComponent(".agents/temp/termos-store-tests", isDirectory: true)
    if FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".agents").path) {
        return base
    }
    return FileManager.default.temporaryDirectory.appendingPathComponent(
        "termos-store-tests", isDirectory: true)
}
