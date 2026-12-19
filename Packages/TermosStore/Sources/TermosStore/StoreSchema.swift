import CoreData
import Darwin
import Foundation
import SwiftData

/// The current schema. Version 5 adds sections inside host folders.
public enum TermosStoreSchemaV5: VersionedSchema {
    public static var versionIdentifier: Schema.Version {
        Schema.Version(5, 0, 0)
    }

    public static var models: [any PersistentModel.Type] {
        [
            Folder.self, FolderSection.self, Identity.self, Host.self, Forward.self, SecretLedgerEntry.self,
            NetworkRoute.self, SavedPassword.self,
        ]
    }
}

public enum TermosStoreMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [
            TermosStoreSchemaV1.self, TermosStoreSchemaV2.self, TermosStoreSchemaV3.self, TermosStoreSchemaV4.self,
            TermosStoreSchemaV5.self,
        ]
    }

    public static var stages: [MigrationStage] {
        [migrateV1toV2, migrateV2toV3, migrateV3toV4, migrateV4toV5]
    }

    /// Version 2 keeps the index columns of version 1 as `legacyTint` and `legacyPalette`.
    /// Changing a column's type is not a lightweight change, so the values are
    /// converted to the new name columns after the lightweight step and then cleared.
    static let migrateV1toV2 = MigrationStage.custom(
        fromVersion: TermosStoreSchemaV1.self,
        toVersion: TermosStoreSchemaV2.self,
        willMigrate: nil,
        didMigrate: { context in
            for host in try context.fetch(FetchDescriptor<TermosStoreSchemaV2.Host>()) {
                host.tintName = TintName(schemaV1Index: host.legacyTint)?.rawValue
                host.paletteID = LegacyPalette.identifier(for: host.legacyPalette)
                host.legacyTint = nil
                host.legacyPalette = nil
            }
            for forward in try context.fetch(FetchDescriptor<TermosStoreSchemaV2.Forward>()) {
                forward.tintName = TintName(schemaV1Index: forward.legacyTint)?.rawValue
                forward.legacyTint = nil
            }
            try context.save()
        }
    )

    /// Adds the route entity and the inverse relationship from hosts to it.
    static let migrateV2toV3 = MigrationStage.lightweight(
        fromVersion: TermosStoreSchemaV2.self,
        toVersion: TermosStoreSchemaV3.self
    )

    /// Renames `usernameOverride` to `username` and adds the host login columns, empty, and the
    /// saved password entity. The logins themselves move later in `CredentialMigration`, which
    /// needs the Keychain.
    static let migrateV3toV4 = MigrationStage.lightweight(
        fromVersion: TermosStoreSchemaV3.self,
        toVersion: TermosStoreSchemaV4.self
    )

    /// Adds the section entity and the optional section of a host. Every host starts without one.
    static let migrateV4toV5 = MigrationStage.lightweight(
        fromVersion: TermosStoreSchemaV4.self,
        toVersion: TermosStoreSchemaV5.self
    )
}

enum LegacyPalette {
    /// The identifier of the terminal palette that index 0 to 2 of the first schema chose.
    static func identifier(for index: Int?) -> String? {
        switch index {
        case 0: "automatic"
        case 1: "night"
        case 2: "day"
        default: nil
        }
    }
}

public let storeFileName = "Termos.store"

public func makeStoreContainer(inMemory: Bool = false) throws -> ModelContainer {
    try makeStoreContainer(configuration: ModelConfiguration(
        isStoredInMemoryOnly: inMemory,
        cloudKitDatabase: .none
    ))
}

/// Why an existing store file was not opened.
public enum StoreOpenError: Error, Equatable {
    /// The store needs a migration, but another process has its files open. Nothing was changed.
    case inUseByAnotherProcess
}

/// Opens the store file in `directory`, creating the directory and the file when they are
/// missing and migrating a file of an older schema version. Before a migration it refuses with
/// `StoreOpenError.inUseByAnotherProcess` when another process has the files open or
/// `otherInstanceRunning` returns true, and it takes a copy of the file, see `StoreBackup`.
public func makeStoreContainer(
    directory: URL,
    otherInstanceRunning: () -> Bool = { false }
) throws -> ModelContainer {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(storeFileName)
    if StoreBackup.versionNeedingMigration(of: url) != nil {
        try StoreUsage.requireExclusiveUse(of: url, otherInstanceRunning: otherInstanceRunning)
        try StoreBackup.preserveBeforeMigration(of: url)
        // The copy takes a moment; another Termos may have opened the store meanwhile.
        try StoreUsage.requireExclusiveUse(of: url, otherInstanceRunning: otherInstanceRunning)
    }
    return try makeStoreContainer(configuration: ModelConfiguration(url: url, cloudKitDatabase: .none))
}

/// Which processes have a store open. A migration under a process that still writes with the
/// older model corrupts the entity numbers of its rows.
public enum StoreUsage {
    static let suffixes = ["", "-wal", "-shm"]

    /// Processes of this user other than the current one with the store file, its `-wal` or its
    /// `-shm` open.
    public static func otherProcesses(using storeURL: URL) -> Set<pid_t> {
        let me = getpid()
        var found = Set<pid_t>()
        for suffix in suffixes {
            guard let real = realpath(storeURL.path + suffix, nil) else { continue }
            defer { free(real) }
            var pids = [pid_t](repeating: 0, count: 4096)
            let bytes = pids.withUnsafeMutableBytes { buffer in
                proc_listpidspath(
                    UInt32(PROC_ALL_PIDS), 0, real, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY),
                    buffer.baseAddress, Int32(buffer.count))
            }
            guard bytes > 0 else { continue }
            for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where pid > 0 && pid != me {
                found.insert(pid)
            }
        }
        return found
    }

    static func requireExclusiveUse(of storeURL: URL, otherInstanceRunning: () -> Bool) throws {
        if otherInstanceRunning() || !otherProcesses(using: storeURL).isEmpty {
            throw StoreOpenError.inUseByAnotherProcess
        }
    }
}

/// A copy of a store file taken before a migration changes it, so a bad migration can be undone
/// by replacing the store files with the copy.
public enum StoreBackup {
    /// The copy of a store of schema version `major` taken on `date`, next to `storeURL`:
    /// `Termos-backup-v3-2026-12-19.store`. It is a single file without `-wal` or `-shm`.
    public static func backupURL(for storeURL: URL, major: Int, date: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return storeURL.deletingLastPathComponent()
            .appendingPathComponent("Termos-backup-v\(major)-\(formatter.string(from: date)).store")
    }

    /// A finished copy of version `major` next to `storeURL`, dated or of the undated form
    /// `Termos-backup-v2.store` that earlier builds wrote.
    public static func existingBackup(for storeURL: URL, major: Int) -> URL? {
        let directory = storeURL.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let undated = "Termos-backup-v\(major).store"
        let datedPrefix = "Termos-backup-v\(major)-"
        let name = names.sorted().first { name in
            name == undated || (name.hasPrefix(datedPrefix) && name.hasSuffix(".store"))
        }
        return name.map { directory.appendingPathComponent($0) }
    }

    /// The schema major version of a store file that needs a migration, or nil for a missing,
    /// current or unknown file.
    static func versionNeedingMigration(of storeURL: URL) -> Int? {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: storeURL)
        else { return nil }
        if isCompatible(TermosStoreSchemaV5.self, metadata) { return nil }
        let older: [any VersionedSchema.Type] = [
            TermosStoreSchemaV4.self, TermosStoreSchemaV3.self, TermosStoreSchemaV2.self, TermosStoreSchemaV1.self,
        ]
        return older.first(where: { isCompatible($0, metadata) })?.versionIdentifier.major
    }

    /// Copies the store when it needs a migration and no finished copy of its version exists.
    /// Returns the copy, or nil when nothing was copied. A failed copy throws, so the store is not
    /// migrated without one.
    ///
    /// The copy is a consistent snapshot through the SQLite backup API, written under a temporary
    /// name, checked with `integrity_check` and per-table row counts, then renamed. Leftovers of an
    /// interrupted copy are removed first; a finished copy is never overwritten.
    @discardableResult
    public static func preserveBeforeMigration(of storeURL: URL) throws -> URL? {
        guard let major = versionNeedingMigration(of: storeURL) else { return nil }
        guard existingBackup(for: storeURL, major: major) == nil else { return nil }
        let backup = backupURL(for: storeURL, major: major)
        let files = FileManager.default
        removeLeftovers(major: major, in: backup.deletingLastPathComponent())
        let staging = backup.deletingLastPathComponent()
            .appendingPathComponent(".\(backup.lastPathComponent).partial-\(UUID().uuidString)")
        do {
            try SQLiteSnapshot.copy(from: storeURL, to: staging)
            try files.moveItem(at: staging, to: backup)
        } catch {
            for suffix in StoreUsage.suffixes { try? files.removeItem(atPath: staging.path + suffix) }
            throw StoreError.saveFailed
        }
        return backup
    }

    /// Removes partial copies of version `major` from any day, and the `-wal` and `-shm` files of
    /// copies that do not exist. Only called while no finished copy of the version exists.
    private static func removeLeftovers(major: Int, in directory: URL) {
        let files = FileManager.default
        let partialPrefix = ".Termos-backup-v\(major)"
        let copyPrefix = "Termos-backup-v\(major)"
        for name in (try? files.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let partial = name.hasPrefix(partialPrefix) && name.contains(".store.partial")
            let journal = name.hasPrefix(copyPrefix) && (name.hasSuffix(".store-wal") || name.hasSuffix(".store-shm"))
            if partial || journal { try? files.removeItem(at: directory.appendingPathComponent(name)) }
        }
    }

    private static func isCompatible(_ version: any VersionedSchema.Type, _ metadata: [String: Any]) -> Bool {
        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: Schema(versionedSchema: version)) else {
            return false
        }
        return model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata)
    }
}

/// The directory of the store that the app uses by default: `Termos` in Application Support.
public func defaultStoreDirectory() throws -> URL {
    try FileManager.default
        .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("Termos", isDirectory: true)
}

private func makeStoreContainer(configuration: ModelConfiguration) throws -> ModelContainer {
    try ModelContainer(
        for: Schema(versionedSchema: TermosStoreSchemaV5.self),
        migrationPlan: TermosStoreMigrationPlan.self,
        configurations: [configuration]
    )
}
