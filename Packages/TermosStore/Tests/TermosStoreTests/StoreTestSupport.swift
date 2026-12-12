import Foundation
import SwiftData
import Testing

@testable import TermosStore

struct StoreFixture {
    let container: ModelContainer
    let secrets: InMemorySecretStore
    let folders: LiveFolderRepository
    let identities: LiveIdentityRepository
    let hosts: LiveHostRepository
    let forwards: LiveForwardRepository

    init(secrets: InMemorySecretStore = InMemorySecretStore()) throws {
        let container = try makeStoreContainer(inMemory: true)
        self.container = container
        self.secrets = secrets
        self.folders = LiveFolderRepository(container: container, secretStore: secrets)
        self.identities = LiveIdentityRepository(container: container, secretStore: secrets)
        self.hosts = LiveHostRepository(container: container, secretStore: secrets)
        self.forwards = LiveForwardRepository(container: container, secretStore: secrets)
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
