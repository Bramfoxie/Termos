import Foundation
import SQLite3
import SwiftData
import Testing

@testable import TermosStore

@Test func migratingAVersion2StoreKeepsACopyOfItsFiles() async throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    let backup = StoreBackup.backupURL(for: storeURL, major: 2)

    _ = try makeStoreContainer(directory: directory)
    #expect(FileManager.default.fileExists(atPath: backup.path))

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

/// Runs `tail -f` on `file`, so another process holds it open, until the returned process is stopped.
private func holdOpen(_ file: URL) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
    process.arguments = ["-f", file.path]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    for _ in 0..<200 where StoreUsage.otherProcesses(using: file).isEmpty {
        Thread.sleep(forTimeInterval: 0.01)
    }
    return process
}

@Test func aStoreOpenInAnotherProcessIsNotMigratedOrTouched() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    let original = try Data(contentsOf: storeURL)
    let holder = try holdOpen(storeURL)
    defer { holder.terminate(); holder.waitUntilExit() }
    #expect(StoreUsage.otherProcesses(using: storeURL) == [holder.processIdentifier])

    #expect(throws: StoreOpenError.inUseByAnotherProcess) { try makeStoreContainer(directory: directory) }
    #expect(try Data(contentsOf: storeURL) == original)
    // A live WAL connection of the other process already has the -wal and -shm files.
    let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(names.isSubset(of: StoreUsage.suffixes.map { storeFileName + $0 }))
}

@Test func anotherRunningInstanceStopsTheMigration() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(throws: StoreOpenError.inUseByAnotherProcess) {
        try makeStoreContainer(directory: directory, otherInstanceRunning: { true })
    }
    let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(names.isSubset(of: StoreUsage.suffixes.map { storeFileName + $0 }))
}

@Test func aCurrentStoreOpensWhileAnotherInstanceRuns() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try makeStoreContainer(directory: directory)
    _ = try makeStoreContainer(directory: directory, otherInstanceRunning: { true })
}

@Test func theCopyIsOneFileThatHoldsCommittedRowsFromTheLog() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    // A connection of this process keeps a committed change in the -wal file only.
    var writer: OpaquePointer?
    #expect(sqlite3_open(storeURL.path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    #expect(sqlite3_exec(writer, "PRAGMA wal_autocheckpoint=0; UPDATE ZHOST SET ZLABEL = 'only-in-log' WHERE ZLABEL = 'host-0'", nil, nil, nil) == SQLITE_OK)
    #expect(FileManager.default.fileExists(atPath: storeURL.path + "-wal"))

    let backup = try #require(try StoreBackup.preserveBeforeMigration(of: storeURL))
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let leftovers = names.filter { $0.hasPrefix(backup.lastPathComponent + "-") || $0.contains(".partial") }
    #expect(leftovers.isEmpty)

    var reader: OpaquePointer?
    #expect(sqlite3_open_v2(backup.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(reader) }
    var statement: OpaquePointer?
    #expect(sqlite3_prepare_v2(reader, "SELECT count(*) FROM ZHOST WHERE ZLABEL = 'only-in-log'", -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    #expect(sqlite3_step(statement) == SQLITE_ROW)
    #expect(sqlite3_column_int(statement, 0) == 1)
}

@Test func leftoversOfAnInterruptedCopyDoNotBlockTheNextLaunch() throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent(storeFileName)
    let backup = StoreBackup.backupURL(for: storeURL, major: 2)
    let partial = directory.appendingPathComponent(".\(backup.lastPathComponent).partial-1234")
    try Data("half".utf8).write(to: partial)
    try Data("stray".utf8).write(to: URL(fileURLWithPath: backup.path + "-shm"))
    try Data("stray".utf8).write(to: URL(fileURLWithPath: backup.path + "-wal"))

    _ = try makeStoreContainer(directory: directory)
    let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(names.contains(backup.lastPathComponent))
    #expect(!names.contains(partial.lastPathComponent))
    #expect(!names.contains(backup.lastPathComponent + "-shm"))
    #expect(!names.contains(backup.lastPathComponent + "-wal"))
}
