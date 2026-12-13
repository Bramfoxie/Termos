import Foundation
import SwiftData

public enum TermosStoreSchemaV2: VersionedSchema {
    public static var versionIdentifier: Schema.Version {
        Schema.Version(2, 0, 0)
    }

    public static var models: [any PersistentModel.Type] {
        [Folder.self, Identity.self, Host.self, Forward.self, SecretLedgerEntry.self]
    }
}

public enum TermosStoreMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [TermosStoreSchemaV1.self, TermosStoreSchemaV2.self]
    }

    public static var stages: [MigrationStage] {
        [migrateV1toV2]
    }

    /// Version 2 keeps the index columns of version 1 as `legacyTint` and `legacyPalette`.
    /// Changing a column's type is not a lightweight change, so the values are
    /// converted to the new name columns after the lightweight step and then cleared.
    static let migrateV1toV2 = MigrationStage.custom(
        fromVersion: TermosStoreSchemaV1.self,
        toVersion: TermosStoreSchemaV2.self,
        willMigrate: nil,
        didMigrate: { context in
            for host in try context.fetch(FetchDescriptor<Host>()) {
                host.tintName = TintName(schemaV1Index: host.legacyTint)?.rawValue
                host.paletteID = LegacyPalette.identifier(for: host.legacyPalette)
                host.legacyTint = nil
                host.legacyPalette = nil
            }
            for forward in try context.fetch(FetchDescriptor<Forward>()) {
                forward.tintName = TintName(schemaV1Index: forward.legacyTint)?.rawValue
                forward.legacyTint = nil
            }
            try context.save()
        }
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
/// missing and migrating a file of an older schema version.
public func makeStoreContainer(directory: URL) throws -> ModelContainer {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return try makeStoreContainer(configuration: ModelConfiguration(
        url: directory.appendingPathComponent(storeFileName),
        cloudKitDatabase: .none
    ))
}

/// The directory of the store that the app uses by default: `Termos` in Application Support.
public func defaultStoreDirectory() throws -> URL {
    try FileManager.default
        .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("Termos", isDirectory: true)
}

private func makeStoreContainer(configuration: ModelConfiguration) throws -> ModelContainer {
    try ModelContainer(
        for: Schema(versionedSchema: TermosStoreSchemaV2.self),
        migrationPlan: TermosStoreMigrationPlan.self,
        configurations: [configuration]
    )
}
