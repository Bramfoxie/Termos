import CoreData
import Foundation
import SwiftData

/// The current schema. Version 3 adds network routes to version 2.
public enum TermosStoreSchemaV3: VersionedSchema {
    public static var versionIdentifier: Schema.Version {
        Schema.Version(3, 0, 0)
    }

    public static var models: [any PersistentModel.Type] {
        [Folder.self, Identity.self, Host.self, Forward.self, SecretLedgerEntry.self, NetworkRoute.self]
    }
}

public enum TermosStoreMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [TermosStoreSchemaV1.self, TermosStoreSchemaV2.self, TermosStoreSchemaV3.self]
    }

    public static var stages: [MigrationStage] {
        [migrateV1toV2, migrateV2toV3]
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

/// Opens the store file in `directory`, creating the directory and the file when they are
/// missing and migrating a file of an older schema version. Before the first migration of a
/// file, it is copied next to it, see `StoreBackup`.
public func makeStoreContainer(directory: URL) throws -> ModelContainer {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(storeFileName)
    try StoreBackup.preserveBeforeMigration(of: url)
    return try makeStoreContainer(configuration: ModelConfiguration(url: url, cloudKitDatabase: .none))
}

/// A copy of a store file taken before a migration changes it, so a bad migration can be undone
/// by replacing the store files with the copy.
public enum StoreBackup {
    /// The copy of a store of schema version `major`: `Termos-backup-v2.store` next to `storeURL`.
    /// It is a single file without `-wal` or `-shm`.
    public static func backupURL(for storeURL: URL, major: Int) -> URL {
        storeURL.deletingLastPathComponent().appendingPathComponent("Termos-backup-v\(major).store")
    }

    /// The schema major version of a store file that needs a migration, or nil for a missing,
    /// current or unknown file.
    static func versionNeedingMigration(of storeURL: URL) -> Int? {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: storeURL)
        else { return nil }
        if isCompatible(TermosStoreSchemaV3.self, metadata) { return nil }
        let older: [any VersionedSchema.Type] = [TermosStoreSchemaV2.self, TermosStoreSchemaV1.self]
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
        let backup = backupURL(for: storeURL, major: major)
        let files = FileManager.default
        guard !files.fileExists(atPath: backup.path) else { return nil }
        removeLeftovers(of: backup)
        let staging = backup.deletingLastPathComponent()
            .appendingPathComponent(".\(backup.lastPathComponent).partial-\(UUID().uuidString)")
        do {
            try SQLiteSnapshot.copy(from: storeURL, to: staging)
            try files.moveItem(at: staging, to: backup)
        } catch {
            for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: staging.path + suffix) }
            throw StoreError.saveFailed
        }
        return backup
    }

    /// Removes partial copies and the `-wal` and `-shm` files of a copy that does not exist.
    private static func removeLeftovers(of backup: URL) {
        let files = FileManager.default
        let directory = backup.deletingLastPathComponent()
        let partialPrefix = ".\(backup.lastPathComponent).partial"
        for name in (try? files.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(partialPrefix) {
            try? files.removeItem(at: directory.appendingPathComponent(name))
        }
        for suffix in ["-wal", "-shm"] {
            try? files.removeItem(atPath: backup.path + suffix)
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
        for: Schema(versionedSchema: TermosStoreSchemaV3.self),
        migrationPlan: TermosStoreMigrationPlan.self,
        configurations: [configuration]
    )
}
