import Foundation
import SwiftData
import TermosStore
import Testing
@testable import TermosBackup

@StoreActor
@Test(arguments: [true, false])
func restoresEveryRecordKindAndPortableField(includeSecrets: Bool) async throws {
    let source = try LibraryFixture(populate: true)
    let destination = try LibraryFixture()
    let before = try source.library.snapshot().ordered
    let data = try await source.service.export(
        password: "a backup password", settings: changedSettings,
        options: BackupExportOptions(includeSecrets: includeSecrets)
    )

    let inspected = try await destination.service.inspect(data, password: "a backup password")
    let preview = inspected.preview(for: .replaceMatching)
    #expect(preview.newRecords == before.records)
    #expect(preview.existingRecords.isEmpty)
    #expect(preview.recordsWithoutSecrets.count == (includeSecrets ? 0 : 3))
    #expect(preview.problems.isEmpty)
    #expect(try destination.library.snapshot() == LibraryArchive())
    #expect(try destination.secrets.listReferences().isEmpty)
    #expect(destination.trust.pins.isEmpty)

    let restored = try destination.service.apply(inspected, mode: .replaceMatching)
    #expect(restored.restored == preview.newRecords)
    #expect(restored.settings == changedSettings)
    #expect(restored.recordsWithoutSecrets == preview.recordsWithoutSecrets)
    var expected = before
    if !includeSecrets {
        expected.keys = try before.keys.map { try changed($0, ["hasPrivateKey": false, "hasPassphrase": false]) }
        expected.hosts = try before.hosts.map { try changed($0, ["hasPassword": false]) }
        expected.savedPasswords = try before.savedPasswords.map { try changed($0, ["hasSecret": false]) }
    }
    #expect(try destination.library.snapshot().ordered == expected)
    let original = try source.library.secrets(of: before, in: source.secrets)
    #expect(original.count == 3)
    let copied = try destination.library.secrets(of: expected, in: destination.secrets)
    #expect(copied == (includeSecrets ? original : ArchiveSecrets()))
    let routes = LiveNetworkRouteRepository(container: destination.container)
    let route = try #require(try routes.list().first { $0.via == .interface })
    #expect(!route.enabled)
    #expect(route.interface == nil)
    #expect(!route.replacesExisting)
    #expect(throws: StoreError.invalidRouteInterface) { try routes.setEnabled(true, for: route.id) }
    #expect(try routes.list().allSatisfy { !$0.enabled })
    #expect(destination.trust.pins == source.trust.pins)
}

@StoreActor
@Test
func anUntitledRouteIsListedByItsDestination() throws {
    let source = try LibraryFixture(populate: true)
    let context = ModelContext(source.container)
    for route in try context.fetch(FetchDescriptor<NetworkRoute>()) { route.name = "" }
    try context.save()

    let records = try source.library.snapshot().records.filter { $0.kind == .route }
    #expect(records.map(\.name).sorted() == ["10.42.0.0/16", "Main"])
}

@StoreActor
@Test
func bothApplyModesKeepUnrelatedRecordsAndUseThePreviewedIDs() async throws {
    let source = try LibraryFixture(populate: true)
    let archive = try source.library.snapshot()
    let replacement = try #require(archive.hosts.first { $0.label == "Main" })
    let key = try #require(archive.keys.first)
    let destination = try LibraryFixture()
    let ref = UUID()
    try destination.secrets.save(LibraryFixture.keyText, ref: ref)
    let localKey = Identity(
        id: key.id, name: "Local key", kind: .key, secret: .privateKey(ref),
        publicKeyFingerprint: "SHA256:local", keyType: "RSA"
    )
    let localHost = Host(
        id: replacement.id, label: "Local host", hostname: "local.test", identity: localKey,
        username: "local", authMethod: .key
    )
    let unrelated = Host(label: "Unrelated", hostname: "other.test", jumpHost: localHost)
    let context = ModelContext(destination.container)
    context.insert(localHost)
    context.insert(unrelated)
    try context.save()

    let file = try await source.service.export(password: "safe", settings: changedSettings)
    let inspection = try await destination.service.inspect(file, password: "safe")
    #expect(inspection.preview(for: .addMissing).existingRecords.count == 2)

    let added = try destination.service.apply(inspection, mode: .addMissing)
    #expect(added.settings == nil)
    #expect(try destination.library.snapshot().hosts.first { $0.id == replacement.id }?.label == "Local host")
    #expect(try destination.library.snapshot().keys.first { $0.id == key.id }?.name == "Local key")
    #expect(throws: BackupError.stalePreview) { try destination.service.apply(inspection, mode: .replaceMatching) }

    let repeated = try await destination.service.inspect(file, password: "safe")
    let result = try destination.service.apply(repeated, mode: .replaceMatching)
    #expect(result.settings == changedSettings)
    #expect(!result.recordsWithoutSecrets.contains { $0.id == key.id })
    let after = try destination.library.snapshot()
    #expect(after.hosts.first { $0.id == replacement.id } == replacement)
    #expect(after.hosts.first { $0.id == unrelated.id }?.jumpHostID == replacement.id)
    #expect(after.keys.first { $0.id == key.id }?.publicKeyFingerprint == "SHA256:local")
    #expect(try destination.secrets.listReferences() == [ref])
}

@StoreActor
@Test
func validatesRelationsAgainstTheDestinationAndSelectedMode() async throws {
    let source = try LibraryFixture(populate: true)
    var archive = try source.library.snapshot()
    let main = try #require(archive.hosts.first { $0.label == "Main" })
    let jump = try #require(archive.hosts.first { $0.id == main.jumpHostID })
    archive.hosts = [main]
    archive.keys = []
    archive.folders = []
    let file = try BackupEnvelope.seal(
        JSONEncoder().encode(BackupPayload(archive: archive, secrets: ArchiveSecrets(), hostKeys: [], settings: .init())),
        password: "safe"
    )
    let empty = try LibraryFixture()
    let rejected = try await empty.service.inspect(file, password: "safe")
    for mode in BackupApplyMode.allCases {
        let problems = rejected.preview(for: mode).problems
        #expect(problems.contains(.invalidRecord(.host, main.id, .unknownHost)))
        #expect(problems.contains(.invalidRecord(.host, main.id, .unknownFolder)))
        #expect(problems.contains(.invalidRecord(.host, main.id, .unknownKey)))
        #expect(throws: BackupError.invalidContents) { try empty.service.apply(rejected, mode: mode) }
    }
    #expect(try empty.library.snapshot() == LibraryArchive())

    let target = ModelContext(source.container)
    let hosts = try target.fetch(FetchDescriptor<TermosStore.Host>())
    let targetJump = try #require(hosts.first { $0.id == jump.id })
    let targetMain = try #require(hosts.first { $0.id == main.id })
    targetMain.jumpHost = nil
    targetJump.jumpHost = targetMain
    try target.save()
    let cycle = try await source.service.inspect(file, password: "safe")
    #expect(cycle.preview(for: .addMissing).problems.isEmpty)
    #expect(cycle.preview(for: .replaceMatching).problems.contains(.invalidRecord(.host, main.id, .jumpHostCycle)))

    targetJump.jumpHost = nil
    try target.save()
    let resolved = try await source.service.inspect(file, password: "safe")
    #expect(resolved.preview(for: .replaceMatching).problems.isEmpty)
    _ = try source.service.apply(resolved, mode: .replaceMatching)
    #expect(try source.library.snapshot().hosts.first { $0.id == main.id }?.jumpHostID == jump.id)
}

@StoreActor
@Test
func invalidRecordsAreReportedWithoutChangingTheDestination() async throws {
    let source = try LibraryFixture(populate: true)
    var archive = try source.library.snapshot()
    var forward = try #require(archive.forwards.first)
    let encoded = try JSONEncoder().encode(forward)
    var fields = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    fields["rules"] = []
    forward = try JSONDecoder().decode(ForwardSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
    archive.forwards = [forward, forward]
    let file = try BackupEnvelope.seal(
        JSONEncoder().encode(BackupPayload(archive: archive, secrets: ArchiveSecrets(), hostKeys: [], settings: .init())),
        password: "safe"
    )
    let destination = try LibraryFixture()
    let inspection = try await destination.service.inspect(file, password: "safe")
    let problems = inspection.preview(for: .addMissing).problems
    #expect(problems.contains(.invalidRecord(.forward, forward.id, .incompleteRule)))
    #expect(problems.contains(.duplicateRecord(.forward, forward.id)))
    #expect(throws: BackupError.invalidContents) { try destination.service.apply(inspection, mode: .addMissing) }
    #expect(try destination.library.snapshot() == LibraryArchive())
}

func changed<T: Codable>(_ value: T, _ fields: [String: Any]) throws -> T {
    var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    object.merge(fields) { _, new in new }
    return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object))
}

var changedSettings: BackupSettings {
    var settings = BackupSettings()
    settings.language = "ru"
    settings.disconnectOnLock = true
    settings.defaultPalette = 2
    settings.fontFamily = "Menlo"
    settings.fontSize = 19.5
    settings.cursorBlink = false
    settings.clipboardWritePolicy = "deny"
    settings.confirmPaste = false
    settings.scrollbackLines = 34_000
    settings.restoreForwardsAtLaunch = false
    settings.aiEnabled = true
    settings.aiPort = 61_348
    settings.aiConfirmation = "autoRun"
    settings.aiCloseBehavior = "disconnect"
    settings.aiShowsTabs = false
    settings.homeLayout = "list"
    settings.hostSort = "address"
    settings.accent = "teal"
    return settings
}

@StoreActor
final class LibraryFixture {
    static let keyText = "-----BEGIN OPENSSH PRIVATE KEY-----\nfixture\n-----END OPENSSH PRIVATE KEY-----\n"
    let container: ModelContainer
    let library: LiveLibraryArchiveRepository
    let secrets = InMemorySecretStore()
    let trust = MemoryTrust()
    let service: BackupService

    init(populate: Bool = false) throws {
        container = try makeStoreContainer(inMemory: true)
        library = LiveLibraryArchiveRepository(container: container)
        service = BackupService(library: library, secrets: secrets, hostKeys: trust)
        if populate { try seed() }
    }

    private func seed() throws {
        let context = ModelContext(container)
        let earlier = Date(timeIntervalSinceReferenceDate: 123_456.25)
        let later = Date(timeIntervalSinceReferenceDate: 987_654.125)
        let hosts = Folder(name: "Servers", symbol: "os:ubuntu", color: .teal, kind: .hosts, sortIndex: 5, createdAt: earlier)
        let forwards = Folder(name: "Tunnels", symbol: "bolt.fill", color: .amber, kind: .forwards, sortIndex: 7, createdAt: later)
        let keyRef = UUID()
        let passphraseRef = UUID()
        let passwordRef = UUID()
        try secrets.save(Self.keyText, ref: keyRef)
        try secrets.save("test key passphrase", ref: passphraseRef)
        try secrets.save("test password", ref: passwordRef)
        let spareRef = UUID()
        try secrets.save("spare password", ref: spareRef)
        let key = Identity(
            name: "Private key", kind: .key, secret: .privateKey(keyRef),
            passphraseRef: passphraseRef, publicKeyFingerprint: "SHA256:fixture", keyType: "ED25519",
            sortIndex: 9, createdAt: earlier
        )
        let spare = SavedPassword(name: "Old login", username: "admin", secretRef: spareRef, createdAt: later)
        let agent = Host(label: "Agent", hostname: "agent.test", username: "agent", authMethod: .agent, sortIndex: 2)
        let jump = Host(
            label: "Jump", hostname: "jump.test", username: "bridge", authMethod: .password,
            passwordRef: passwordRef, sortIndex: 1, createdAt: later
        )
        let web = FolderSection(title: "Web", sortIndex: 0, isCollapsed: true, createdAt: earlier, folder: hosts)
        let data = FolderSection(title: "Data", sortIndex: 1, createdAt: later, folder: hosts)
        context.insert(web)
        context.insert(data)
        let main = Host(
            label: "Main", hostname: "server.test", port: 2227, folder: hosts, identity: key,
            username: "custom", authMethod: .key, jumpHost: jump, symbol: "os:ubuntu", tint: .coral,
            paletteID: "night", fontFamily: "Menlo", fontSize: 18.5, startupCommand: "printf hello",
            aiVisible: true, aiConfirmation: .alwaysConfirm, aiTab: .off, isPinned: true, pinOrder: 8,
            detectedOS: "linux", sortIndex: 14, createdAt: earlier, lastConnectedAt: later
        )
        let forward = Forward(
            name: "Remote forwarding", kind: .remote, host: main, folder: forwards, enabled: true,
            autoStart: .always, tint: .violet, sortIndex: 2, createdAt: earlier, lastConnectedAt: later
        )
        forward.rulesData = Forward.encodeRules([
            ForwardRule(bindAddress: "::1", listenPort: 0, destinationHost: "jump.test", destinationPort: 4242),
            ForwardRule(bindAddress: "127.0.0.1", listenPort: 4500, destinationHost: "server.test", destinationPort: 2227),
        ]) ?? Data()
        let route = NetworkRoute(
            name: "Via VPN", enabled: true, destinationKind: .host, host: main, via: .interface,
            replacesExisting: true, sortIndex: 22, createdAt: earlier
        )
        route.interfaceData = try #require(NetworkRoute.encodeInterface(
            RouteInterfaceIdentity(name: "utun9", kind: "vpn", serviceID: "source-mac-id", vpnID: "source-vpn")
        ))
        let direct = NetworkRoute(
            name: "Direct", enabled: true, destinationKind: .address, address: "10.42.0.0/16",
            via: .direct, sortIndex: 3, createdAt: later
        )
        main.section = web
        context.insert(agent)
        context.insert(spare)
        context.insert(forward)
        context.insert(route)
        context.insert(direct)
        try context.save()
        trust.pins = [samplePin(endpoint: .init(hostname: main.hostname, port: main.port))]
    }
}

@StoreActor
final class MemoryTrust: BackupHostKeyStore {
    var pins: [BackupHostKey] = []

    func keys(for endpoints: Set<BackupEndpoint>) throws -> [BackupHostKey] {
        pins.filter { endpoints.contains($0.endpoint) }
    }

    func restore(_ keys: [BackupHostKey], mode: BackupApplyMode, commit: () throws -> Void) throws {
        try commit()
        for key in keys {
            let index = pins.firstIndex { $0.endpoint == key.endpoint && $0.algorithm == key.algorithm }
            if let index {
                if mode == .replaceMatching { pins[index] = key }
            } else {
                pins.append(key)
            }
        }
    }
}

func samplePin(endpoint: BackupEndpoint, value: UInt8 = 7) -> BackupHostKey {
    let algorithm = "ssh-ed25519"
    var blob = Data([0, 0, 0, UInt8(algorithm.utf8.count)])
    blob.append(contentsOf: algorithm.utf8)
    blob.append(contentsOf: [0, 0, 0, 32])
    blob.append(Data(repeating: value, count: 32))
    return BackupHostKey(endpoint: endpoint, algorithm: algorithm, blob: blob)
}
