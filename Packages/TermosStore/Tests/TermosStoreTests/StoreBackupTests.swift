import Foundation
import SwiftData
import Testing

@testable import TermosStore

@Test func migratingAVersion2StoreKeepsACopyOfItsFiles() async throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    let original = try Data(contentsOf: storeURL)
    let backup = StoreBackup.backupURL(for: storeURL, major: 2)

    _ = try makeStoreContainer(directory: directory)
    #expect(try Data(contentsOf: backup) == original)

    // The copy opens with the version 2 schema alone, so it can replace the migrated store.
    let container = try ModelContainer(
        for: Schema(versionedSchema: TermosStoreSchemaV2.self),
        configurations: [ModelConfiguration(url: backup, cloudKitDatabase: .none)])
    let hosts = try ModelContext(container).fetch(FetchDescriptor<TermosStoreSchemaV2.Host>())
    #expect(hosts.count == 6)
}

@Test func theFirstCopyIsNeverOverwritten() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    let backup = StoreBackup.backupURL(for: storeURL, major: 2)
    try Data("earlier copy".utf8).write(to: backup)
    #expect(try StoreBackup.preserveBeforeMigration(of: storeURL) == nil)
    #expect(try Data(contentsOf: backup) == Data("earlier copy".utf8))
}

@Test func currentAndMissingStoresAreNotCopied() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("termos-store-backup-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    #expect(try StoreBackup.preserveBeforeMigration(of: storeURL) == nil)
    _ = try makeStoreContainer(directory: directory)
    _ = try makeStoreContainer(directory: directory)
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(!names.contains { $0.contains("backup") })
}

@Test func reopeningAMigratedStoreTakesNoSecondCopy() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    _ = try makeStoreContainer(directory: directory)
    try FileManager.default.removeItem(at: StoreBackup.backupURL(for: storeURL, major: 2))
    _ = try makeStoreContainer(directory: directory)
    #expect(!FileManager.default.fileExists(atPath: StoreBackup.backupURL(for: storeURL, major: 2).path))
}
