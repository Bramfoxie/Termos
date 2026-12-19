import Foundation
import SwiftData
import Testing

@testable import TermosStore

private func uuid(_ prefix: String, _ index: Int) -> UUID {
    UUID(uuidString: "\(prefix)0000000-0000-0000-0000-00000000000\(index)")!
}

/// A copy of the version 4 store file in a new directory. The file was written by the code of
/// schema version 4. Folders: F1 Production and F2 Staging (hosts), F3 Tunnels (forwards). Key 1
/// deploy. Hosts: api (F1, key, pinned), db (F1, password A2, jump host api, port 2222), web (F2,
/// ask), nas (no folder, agent, visible to AI). Saved password old (A3), forward Postgres through
/// db in F3, route Office to 10.8.0.0/24.
private func copyVersion4Store() throws -> URL {
    let source = try #require(Bundle.module.url(forResource: "Fixtures/store-v4/Termos", withExtension: "store"))
    let directory = try workspaceTempDirectory()
        .appendingPathComponent("store-v4-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(storeFileName))
    return directory
}

private func fixtureSecrets() -> InMemorySecretStore {
    InMemorySecretStore([
        uuid("A", 1): "-----BEGIN OPENSSH PRIVATE KEY-----\nv4\n-----END OPENSSH PRIVATE KEY-----\n",
        uuid("B", 1): "phrase",
        uuid("A", 2): "db-pw",
        uuid("A", 3): "old-pw",
    ])
}

@Test func aVersion4StoreKeepsEveryRecordWithoutSections() async throws {
    let directory = try copyVersion4Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StoreFixture(container: makeStoreContainer(directory: directory), secrets: fixtureSecrets())

    let folders = try await store.folders.list(kind: nil)
    #expect(folders.map(\.name) == ["Production", "Staging", "Tunnels"])
    #expect(folders.map(\.kind) == [.hosts, .hosts, .forwards])
    #expect(folders.first?.color == .blue)
    #expect(folders.allSatisfy { $0.sections.isEmpty })

    let hosts = try await store.hosts.list(folderID: nil)
    #expect(hosts.map(\.label) == ["api", "db", "web", "nas"])
    #expect(hosts.map(\.folderID) == [uuid("F", 1), uuid("F", 1), uuid("F", 2), nil])
    #expect(hosts.allSatisfy { $0.sectionID == nil && $0.sectionTitle == nil })
    #expect(hosts.map(\.authMethod) == [.key, .password, .ask, .agent])
    #expect(hosts[0].keyID == uuid("1", 1))
    #expect(hosts[0].isPinned)
    #expect(hosts[0].tint == .teal)
    #expect(hosts[1].jumpHostID == uuid("3", 0))
    #expect(hosts[1].port == 2222)
    #expect(hosts[2].startupCommand == "uptime")
    #expect(hosts[3].aiVisible)
    #expect(hosts[3].detectedOS == "Debian 13")
    #expect(try await store.hosts.password(for: uuid("3", 1)) == "db-pw")
    #expect(try await store.keys.secrets(for: uuid("1", 1))?.passphrase == "phrase")
    #expect(try await store.savedPasswords.list().map(\.name) == ["old"])
    #expect(try await store.savedPasswords.password(for: uuid("5", 1)) == "old-pw")
    let forwards = try await store.forwards.list(folderID: nil)
    #expect(forwards.map(\.name) == ["Postgres"])
    #expect(forwards.first?.hostID == uuid("3", 1))
    #expect(forwards.first?.folderID == uuid("F", 3))
    #expect(forwards.first?.rules.map(\.listenPort) == [15432])
    #expect(try await store.routes.list().map(\.address) == ["10.8.0.0/24"])
}

@Test func migratingAVersion4StoreKeepsADatedCopy() async throws {
    let directory = try copyVersion4Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    #expect(StoreBackup.versionNeedingMigration(of: storeURL) == 4)

    _ = try makeStoreContainer(directory: directory)
    let backup = try #require(StoreBackup.existingBackup(for: storeURL, major: 4))
    #expect(backup.lastPathComponent.hasPrefix("Termos-backup-v4-20"))
    #expect(StoreBackup.versionNeedingMigration(of: storeURL) == nil)

    let container = try ModelContainer(
        for: Schema(versionedSchema: TermosStoreSchemaV4.self),
        configurations: [ModelConfiguration(url: backup, cloudKitDatabase: .none)])
    let hosts = try ModelContext(container).fetch(FetchDescriptor<TermosStoreSchemaV4.Host>())
    #expect(hosts.count == 4)
}

@Test func aMigratedVersion4StoreTakesSectionsAndReopens() async throws {
    let directory = try copyVersion4Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let section: FolderSectionSnapshot
    do {
        let store = try StoreFixture(container: makeStoreContainer(directory: directory), secrets: fixtureSecrets())
        section = try await store.folders.createSection(in: uuid("F", 1), title: "Databases")
        _ = try await store.folders.setSectionCollapsed(true, for: section.id)
        _ = try await store.hosts.setSection(section.id, for: uuid("3", 1))
    }
    let reopened = try StoreFixture(container: makeStoreContainer(directory: directory), secrets: fixtureSecrets())
    let folder = try await reopened.folders.get(uuid("F", 1))
    #expect(folder.sections.map(\.title) == ["Databases"])
    #expect(folder.sections.map(\.isCollapsed) == [true])
    #expect(try await reopened.hosts.get(uuid("3", 1)).sectionID == section.id)
    #expect(try await reopened.hosts.get(uuid("3", 0)).sectionID == nil)
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(names.filter { $0.hasPrefix("Termos-backup-v4") }.count == 1)
}
