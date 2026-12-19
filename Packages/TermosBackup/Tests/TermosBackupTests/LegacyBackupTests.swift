import Foundation
import TermosStore
import Testing
@testable import TermosBackup

private let created = Date(timeIntervalSinceReferenceDate: 400_000)
private let keyText = "-----BEGIN OPENSSH PRIVATE KEY-----\nlegacy\n-----END OPENSSH PRIVATE KEY-----\n"

private enum ID {
    static let key = UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!
    static let shared = UUID(uuidString: "A0000000-0000-0000-0000-000000000002")!
    static let spare = UUID(uuidString: "A0000000-0000-0000-0000-000000000003")!
    static let agent = UUID(uuidString: "A0000000-0000-0000-0000-000000000004")!
    static let idleAgent = UUID(uuidString: "A0000000-0000-0000-0000-000000000005")!
    static let api = UUID(uuidString: "B0000000-0000-0000-0000-000000000001")!
    static let db = UUID(uuidString: "B0000000-0000-0000-0000-000000000002")!
    static let nas = UUID(uuidString: "B0000000-0000-0000-0000-000000000003")!
    static let ops = UUID(uuidString: "B0000000-0000-0000-0000-000000000004")!
    static let plain = UUID(uuidString: "B0000000-0000-0000-0000-000000000005")!
}

private func identity(_ id: UUID, _ name: String, _ username: String, _ kind: IdentityKind, secret: Bool = true, passphrase: Bool = false) -> LegacyBackupPayload.Identity {
    LegacyBackupPayload.Identity(
        id: id, name: name, username: username, kind: kind, hasSecret: secret && kind != .agent,
        hasPassphrase: passphrase, publicKeyFingerprint: kind == .key ? "SHA256:legacy" : nil,
        keyType: kind == .key ? "ED25519" : nil, sortIndex: 0, createdAt: created
    )
}

private func host(_ id: UUID, _ label: String, identity: UUID?, override: String = "", jump: UUID? = nil) -> LegacyBackupPayload.Host {
    LegacyBackupPayload.Host(
        id: id, label: label, hostname: "\(label).test", port: 22, folderID: nil, folderName: nil,
        identityID: identity, identityName: nil, usernameOverride: override, jumpHostID: jump, jumpHostLabel: nil,
        symbol: nil, tint: nil, paletteID: nil, fontFamily: nil, fontSize: nil, startupCommand: "",
        aiVisible: true, aiConfirmation: .followDefault, aiTab: .followDefault, isPinned: false, pinOrder: 0,
        detectedOS: "", sortIndex: 0, createdAt: created, lastConnectedAt: nil
    )
}

private func legacyFile(withSecrets: Bool, hosts: [LegacyBackupPayload.Host]? = nil) throws -> Data {
    let payload = LegacyBackupPayload(
        archive: .init(
            folders: [],
            hosts: hosts ?? [
                host(ID.api, "api", identity: ID.key),
                host(ID.db, "db", identity: ID.shared),
                host(ID.nas, "nas", identity: ID.shared, override: "root", jump: ID.api),
                host(ID.ops, "ops", identity: ID.agent),
                host(ID.plain, "plain", identity: nil, override: "pi"),
            ],
            identities: [
                identity(ID.key, "Deploy key", "deploy", .key, passphrase: true),
                identity(ID.shared, "Admin", "admin", .password),
                identity(ID.spare, "Spare", "spare", .password),
                identity(ID.agent, "Agent", "ops", .agent),
                identity(ID.idleAgent, "Idle agent", "idle", .agent),
            ],
            forwards: [], routes: []
        ),
        credentials: withSecrets ? [
            ID.key: .init(username: "deploy", password: nil, privateKey: keyText, passphrase: "key phrase"),
            ID.shared: .init(username: "admin", password: "shared password", privateKey: nil, passphrase: nil),
            ID.spare: .init(username: "spare", password: "spare password", privateKey: nil, passphrase: nil),
        ] : [:],
        hostKeys: [], settings: changedSettings
    )
    return try BackupEnvelope.seal(JSONEncoder().encode(payload), password: "legacy", version: 1)
}

@StoreActor
@Test
func aVersionOneBackupIsRestoredByTheMigrationRules() async throws {
    let destination = try LibraryFixture()
    let inspection = try await destination.service.inspect(legacyFile(withSecrets: true), password: "legacy")
    let preview = inspection.preview(for: .replaceMatching)
    #expect(preview.problems.isEmpty)
    #expect(preview.recordsWithoutSecrets.isEmpty)
    #expect(Set(preview.newRecords.map(\.kind)) == [.host, .key, .savedPassword])

    let result = try destination.service.apply(inspection, mode: .replaceMatching)
    #expect(result.settings == changedSettings)
    let archive = try destination.library.snapshot()
    let hosts = Dictionary(uniqueKeysWithValues: archive.hosts.map { ($0.id, $0) })
    #expect(hosts[ID.api]?.authMethod == .key)
    #expect(hosts[ID.api]?.keyID == ID.key)
    #expect(hosts[ID.api]?.username == "deploy")
    #expect(hosts[ID.db]?.authMethod == .password)
    #expect(hosts[ID.db]?.username == "admin")
    #expect(hosts[ID.nas]?.authMethod == .password)
    #expect(hosts[ID.nas]?.username == "root")
    #expect(hosts[ID.nas]?.jumpHostID == ID.api)
    #expect(hosts[ID.ops]?.authMethod == .agent)
    #expect(hosts[ID.ops]?.username == "ops")
    #expect(hosts[ID.plain]?.authMethod == .ask)
    #expect(hosts[ID.plain]?.username == "pi")
    #expect(archive.keys.map(\.id) == [ID.key])
    #expect(archive.savedPasswords.map(\.id) == [ID.spare])
    #expect(archive.savedPasswords.first?.username == "spare")

    let secrets = try destination.library.secrets(of: archive, in: destination.secrets)
    #expect(secrets.hostPasswords == [ID.db: "shared password", ID.nas: "shared password"])
    #expect(secrets.keys == [ID.key: KeySecrets(privateKey: keyText, passphrase: "key phrase")])
    #expect(secrets.savedPasswords == [ID.spare: "spare password"])
    #expect(try destination.secrets.listReferences().count == 5)
}

@StoreActor
@Test
func aVersionOneBackupWithoutSecretsListsWhatIsMissing() async throws {
    let destination = try LibraryFixture()
    let inspection = try await destination.service.inspect(legacyFile(withSecrets: false), password: "legacy")
    let preview = inspection.preview(for: .replaceMatching)
    #expect(preview.problems.isEmpty)
    #expect(Set(preview.recordsWithoutSecrets.map(\.id)) == [ID.key, ID.db, ID.nas, ID.spare])

    _ = try destination.service.apply(inspection, mode: .replaceMatching)
    let archive = try destination.library.snapshot()
    #expect(archive.hosts.allSatisfy { !$0.hasPassword })
    #expect(archive.hosts.first { $0.id == ID.db }?.authMethod == .password)
    #expect(try destination.secrets.listReferences().isEmpty)
}

@StoreActor
@Test
func aVersionOneHostWithAMissingIdentityIsRejected() async throws {
    let destination = try LibraryFixture()
    let file = try legacyFile(withSecrets: false, hosts: [host(ID.db, "db", identity: UUID())])
    await #expect(throws: BackupError.invalidContents) {
        try await destination.service.inspect(file, password: "legacy")
    }
}

@StoreActor
@Test
func aCurrentPayloadInAVersionOneEnvelopeIsRejected() async throws {
    let source = try LibraryFixture()
    let payload = BackupPayload(archive: LibraryArchive(), secrets: ArchiveSecrets(), hostKeys: [], settings: .init())
    let file = try BackupEnvelope.seal(JSONEncoder().encode(payload), password: "legacy", version: 1)
    await #expect(throws: BackupError.invalidContents) {
        try await source.service.inspect(file, password: "legacy")
    }
}
