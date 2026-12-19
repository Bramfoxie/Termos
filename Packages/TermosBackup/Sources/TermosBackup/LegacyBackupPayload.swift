import Foundation
import TermosStore

/// The payload of backup files of envelope version 1, where login data belonged to shared identities.
struct LegacyBackupPayload: Codable, Sendable {
    struct Archive: Codable, Sendable {
        var folders: [FolderSnapshot]
        var hosts: [Host]
        var identities: [Identity]
        var forwards: [ForwardSnapshot]
        var routes: [ArchivedRoute]
    }

    struct Host: Codable, Sendable {
        let id: UUID
        let label: String
        let hostname: String
        let port: Int
        let folderID: UUID?
        let folderName: String?
        let identityID: UUID?
        let identityName: String?
        let usernameOverride: String
        let jumpHostID: UUID?
        let jumpHostLabel: String?
        let symbol: String?
        let tint: TintName?
        let paletteID: String?
        let fontFamily: String?
        let fontSize: Double?
        let startupCommand: String
        let aiVisible: Bool
        let aiConfirmation: HostCommandConfirmation
        let aiTab: HostAITabVisibility
        let isPinned: Bool
        let pinOrder: Int
        let detectedOS: String
        let sortIndex: Int
        let createdAt: Date
        let lastConnectedAt: Date?
    }

    struct Identity: Codable, Sendable {
        let id: UUID
        let name: String
        let username: String
        let kind: IdentityKind
        let hasSecret: Bool
        let hasPassphrase: Bool
        let publicKeyFingerprint: String?
        let keyType: String?
        let sortIndex: Int
        let createdAt: Date
    }

    struct Credentials: Codable, Sendable {
        let username: String
        let password: String?
        let privateKey: String?
        let passphrase: String?
    }

    let archive: Archive
    let credentials: [UUID: Credentials]
    let hostKeys: [BackupHostKey]
    let settings: BackupSettings

    /// Converts by the rules of the store migration: a host takes the user name and, for a password
    /// identity, its own copy of the password; key identities become keys; a password identity no
    /// host uses becomes a saved password; agent identities are dropped. Throws `invalidContents`
    /// for a host that refers to an identity the file does not contain.
    func converted() throws -> BackupPayload {
        guard credentials.count <= 20_000, archive.identities.count <= 20_000 else { throw BackupError.sizeLimit }
        let identities = Dictionary(archive.identities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var secrets = ArchiveSecrets()
        let hosts = try archive.hosts.map { host -> HostSnapshot in
            let identity = try host.identityID.map { id in
                guard let identity = identities[id] else { throw BackupError.invalidContents }
                return identity
            }
            let method: HostAuthMethod = switch identity?.kind {
            case .password: .password
            case .key: .key
            case .agent: .agent
            case nil: .ask
            }
            if method == .password, let id = identity?.id, let password = credentials[id]?.password {
                secrets.hostPasswords[host.id] = password
            }
            let override = host.usernameOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            return HostSnapshot(
                id: host.id, label: host.label, hostname: host.hostname, port: host.port,
                folderID: host.folderID, folderName: host.folderName,
                username: override.isEmpty ? (identity?.username ?? "") : host.usernameOverride,
                authMethod: method,
                keyID: method == .key ? identity?.id : nil,
                keyName: method == .key ? identity?.name : nil,
                hasPassword: method == .password && identity?.hasSecret == true,
                jumpHostID: host.jumpHostID, jumpHostLabel: host.jumpHostLabel, symbol: host.symbol,
                tint: host.tint, paletteID: host.paletteID, fontFamily: host.fontFamily, fontSize: host.fontSize,
                startupCommand: host.startupCommand, aiVisible: host.aiVisible,
                aiConfirmation: host.aiConfirmation, aiTab: host.aiTab, isPinned: host.isPinned,
                pinOrder: host.pinOrder, detectedOS: host.detectedOS, sortIndex: host.sortIndex,
                createdAt: host.createdAt, lastConnectedAt: host.lastConnectedAt
            )
        }

        let used = Set(archive.hosts.compactMap(\.identityID))
        var keys: [KeySnapshot] = []
        var saved: [SavedPasswordSnapshot] = []
        for identity in archive.identities {
            switch identity.kind {
            case .key:
                keys.append(KeySnapshot(
                    id: identity.id, name: identity.name, hasPrivateKey: identity.hasSecret,
                    hasPassphrase: identity.hasPassphrase, publicKeyFingerprint: identity.publicKeyFingerprint,
                    keyType: identity.keyType, sortIndex: identity.sortIndex, createdAt: identity.createdAt
                ))
                if let privateKey = credentials[identity.id]?.privateKey {
                    secrets.keys[identity.id] = KeySecrets(
                        privateKey: privateKey, passphrase: credentials[identity.id]?.passphrase
                    )
                }
            case .password where !used.contains(identity.id) && identity.hasSecret:
                saved.append(SavedPasswordSnapshot(
                    id: identity.id, name: identity.name, username: identity.username, hasSecret: true,
                    createdAt: identity.createdAt
                ))
                if let password = credentials[identity.id]?.password {
                    secrets.savedPasswords[identity.id] = password
                }
            case .password, .agent:
                break
            }
        }

        return BackupPayload(
            archive: LibraryArchive(
                folders: archive.folders, hosts: hosts, keys: keys, savedPasswords: saved,
                forwards: archive.forwards, routes: archive.routes
            ),
            secrets: secrets, hostKeys: hostKeys, settings: settings
        )
    }
}
