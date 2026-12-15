import Foundation
import SwiftData

/// The second store schema, as shipped. Its entities must not change: stores written
/// by this version are opened through them before they are migrated to the current schema.
public enum TermosStoreSchemaV2: VersionedSchema {
    public static var versionIdentifier: Schema.Version {
        Schema.Version(2, 0, 0)
    }

    public static var models: [any PersistentModel.Type] {
        [Folder.self, Identity.self, Host.self, Forward.self, SecretLedgerEntry.self]
    }

    @Model
    final class Folder {
        @Attribute(.unique) var id: UUID = UUID()
        var name: String = ""
        var symbol: String = "folder.fill"
        var colorName: String? = nil
        var kindRaw: Int = 0
        var sortIndex: Int = 0
        var createdAt: Date = Date()

        @Relationship(deleteRule: .nullify, inverse: \Host.folder)
        var hosts: [Host] = []
        @Relationship(deleteRule: .nullify, inverse: \Forward.folder)
        var forwards: [Forward] = []

        init() {}
    }

    @Model
    final class Identity {
        @Attribute(.unique) var id: UUID = UUID()
        var name: String = ""
        var username: String = ""
        var kindRaw: Int = 0
        var secretStorage: String? = nil
        var passphraseRef: UUID? = nil
        var publicKeyFingerprint: String? = nil
        var keyType: String? = nil
        var sortIndex: Int = 0
        var createdAt: Date = Date()

        @Relationship(deleteRule: .nullify, inverse: \Host.identity)
        var hosts: [Host] = []

        init() {}
    }

    @Model
    final class Host {
        @Attribute(.unique) var id: UUID = UUID()
        var label: String = ""
        var hostname: String = ""
        var port: Int = 22

        var folder: Folder? = nil
        var identity: Identity? = nil

        var usernameOverride: String = ""

        var jumpHost: Host? = nil
        @Relationship(deleteRule: .nullify, inverse: \Host.jumpHost)
        var jumpDependents: [Host] = []

        var symbol: String? = nil
        var tintName: String? = nil
        @Attribute(originalName: "tint") var legacyTint: Int? = nil
        var paletteID: String? = nil
        @Attribute(originalName: "palette") var legacyPalette: Int? = nil
        var fontFamily: String? = nil
        var fontSize: Double? = nil
        var startupCommand: String = ""
        var aiVisible: Bool = false
        var aiConfirmationRaw: Int = 0
        var aiTabRaw: Int = 0
        var isPinned: Bool = false
        var pinOrder: Int = 0
        var detectedOS: String = ""

        @Relationship(deleteRule: .cascade, inverse: \Forward.host)
        var forwards: [Forward] = []

        var sortIndex: Int = 0
        var createdAt: Date = Date()
        var lastConnectedAt: Date? = nil

        init() {}
    }

    @Model
    final class Forward {
        @Attribute(.unique) var id: UUID = UUID()
        var name: String = ""
        var kindRaw: Int = 0
        var rulesData: Data = Data()

        var host: Host
        var folder: Folder? = nil

        var enabled: Bool = false
        var autoStartRaw: Int = 0
        var tintName: String? = nil
        @Attribute(originalName: "tint") var legacyTint: Int? = nil
        var sortIndex: Int = 0
        var createdAt: Date = Date()
        var lastConnectedAt: Date? = nil

        init(host: Host) {
            self.host = host
        }
    }

    @Model
    final class SecretLedgerEntry {
        @Attribute(.unique) var ref: UUID = UUID()
        var stateRaw: Int = 0
        var createdAt: Date = Date()

        init() {}
    }
}
