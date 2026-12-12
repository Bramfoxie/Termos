import Foundation
import SwiftData

public enum TermosStoreSchemaV1: VersionedSchema {
    public static var versionIdentifier: Schema.Version {
        Schema.Version(1, 0, 0)
    }

    public static var models: [any PersistentModel.Type] {
        [Folder.self, Identity.self, Host.self, Forward.self, SecretLedgerEntry.self]
    }
}

public enum TermosStoreMigrationPlan: SchemaMigrationPlan {
    public static var schemas: [any VersionedSchema.Type] {
        [TermosStoreSchemaV1.self]
    }

    public static var stages: [MigrationStage] {
        []
    }
}

public func makeStoreContainer(inMemory: Bool = false) throws -> ModelContainer {
    let configuration = ModelConfiguration(
        isStoredInMemoryOnly: inMemory,
        cloudKitDatabase: .none
    )
    return try ModelContainer(
        for: Schema(versionedSchema: TermosStoreSchemaV1.self),
        migrationPlan: TermosStoreMigrationPlan.self,
        configurations: [configuration]
    )
}
