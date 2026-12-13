import Foundation
import SwiftData
import Testing

@testable import TermosStore

private func uuid(_ prefix: String, _ index: Int) -> UUID {
    UUID(uuidString: "\(prefix)0000000-0000-0000-0000-00000000000\(index)")!
}

/// A copy of the version 1 store file in a new directory. The file was written by the
/// code of schema version 1 and holds 9 hosts, 2 folders, 1 identity, 2 forwards and 1 ledger entry.
private func copyVersion1Store() throws -> URL {
    let source = try #require(Bundle.module.url(forResource: "Fixtures/store-v1/Termos", withExtension: "store"))
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("termos-store-migration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(storeFileName))
    return directory
}

private func fixture(in directory: URL) throws -> StoreFixture {
    try StoreFixture(container: makeStoreContainer(directory: directory))
}

@Test func migrationKeepsEveryHostOfAVersion1Store() async throws {
    let directory = try copyVersion1Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try fixture(in: directory)
    let hosts = try await store.hosts.list(folderID: nil)
    #expect(hosts.map(\.label) == (0..<9).map { "host-\($0)" })
    for (index, host) in hosts.enumerated() {
        #expect(host.id == uuid("3", index))
        #expect(host.hostname == "10.0.0.\(index + 1)")
        #expect(host.port == 22 + index)
        #expect(host.sortIndex == index)
        #expect(host.createdAt == Date(timeIntervalSince1970: 1_700_001_000 + Double(index)))
        #expect(host.aiVisible == (index % 2 == 1))
        #expect(host.folderID == (index % 2 == 0 ? uuid("F", 1) : nil))
        #expect(host.folderName == (index % 2 == 0 ? "Production" : nil))
        #expect(host.identityID == (index % 3 == 0 ? uuid("1", 1) : nil))
        #expect(host.usernameOverride == (index == 2 ? "root" : ""))
        #expect(host.startupCommand == (index == 0 ? "tmux new -A -s main" : ""))
        #expect(host.detectedOS == (index == 0 ? "Ubuntu 24.04" : ""))
        #expect(host.jumpHostID == (index == 1 ? uuid("3", 0) : nil))
        #expect(host.lastConnectedAt == (index == 4 ? Date(timeIntervalSince1970: 1_700_002_000) : nil))
        #expect(host.fontFamily == (index == 1 ? "Menlo" : nil))
        #expect(host.fontSize == (index == 1 ? 14 : nil))
    }
}

@Test func migrationGivesVersion1IndexesTheirNames() async throws {
    let directory = try copyVersion1Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try fixture(in: directory)
    let hosts = try await store.hosts.list(folderID: nil)
    let expected: [TintName?] = [.coral, .orange, .amber, .green, .teal, .blue, .indigo, .violet, nil]
    #expect(hosts.map(\.tint) == expected)
    let palettes: [String?] = [nil, "night", "day", "automatic", nil, nil, nil, nil, nil]
    #expect(hosts.map(\.paletteID) == palettes)
    let forwards = try await store.forwards.list(folderID: nil)
    #expect(forwards.map(\.tint) == [.teal, nil])
}

@Test func migrationLeavesTheNewFieldsAtTheirDefaults() async throws {
    let directory = try copyVersion1Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try fixture(in: directory)
    for host in try await store.hosts.list(folderID: nil) {
        #expect(host.symbol == nil)
        #expect(!host.isPinned)
        #expect(host.pinOrder == 0)
        #expect(host.aiConfirmation == .followDefault)
        #expect(host.aiTab == .followDefault)
    }
    for folder in try await store.folders.list(kind: nil) {
        #expect(folder.color == nil)
    }
    let context = ModelContext(store.container)
    for host in try context.fetch(FetchDescriptor<TermosStore.Host>()) {
        #expect(host.legacyTint == nil)
        #expect(host.legacyPalette == nil)
    }
    for forward in try context.fetch(FetchDescriptor<Forward>()) {
        #expect(forward.legacyTint == nil)
    }
}

@Test func migrationKeepsFoldersIdentitiesForwardsAndLedger() async throws {
    let directory = try copyVersion1Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try fixture(in: directory)
    let folders = try await store.folders.list(kind: nil)
    #expect(folders.map(\.name) == ["Production", "Monitoring"])
    #expect(folders.map(\.symbol) == ["server.rack", "chart.line.uptrend.xyaxis"])
    #expect(folders.map(\.kind) == [.hosts, .forwards])
    #expect(folders.map(\.id) == [uuid("F", 1), uuid("F", 2)])
    #expect(folders.map(\.createdAt) == [Date(timeIntervalSince1970: 1_700_000_000), Date(timeIntervalSince1970: 1_700_000_100)])

    let identities = try await store.identities.list()
    #expect(identities.count == 1)
    let identity = try #require(identities.first)
    #expect(identity.id == uuid("1", 1))
    #expect(identity.name == "deploy")
    #expect(identity.username == "deploy")
    #expect(identity.kind == .key)
    #expect(identity.hasSecret)
    #expect(identity.hasPassphrase)
    #expect(identity.publicKeyFingerprint == "SHA256:abc")
    #expect(identity.keyType == "ED25519")

    let forwards = try await store.forwards.list(folderID: nil)
    #expect(forwards.map(\.name) == ["Postgres", "SOCKS"])
    let postgres = forwards[0]
    #expect(postgres.id == uuid("4", 1))
    #expect(postgres.kind == .local)
    #expect(postgres.hostID == uuid("3", 0))
    #expect(postgres.folderID == uuid("F", 2))
    #expect(postgres.enabled)
    #expect(postgres.autoStart == .always)
    #expect(postgres.lastConnectedAt == Date(timeIntervalSince1970: 1_700_003_500))
    #expect(postgres.rulesCorrupt == false)
    #expect(postgres.rules == [ForwardRule(
        id: uuid("5", 1), bindAddress: "127.0.0.1", listenPort: 15432,
        destinationHost: "10.0.6.20", destinationPort: 5432)])
    let socks = forwards[1]
    #expect(socks.kind == .dynamic)
    #expect(socks.hostID == uuid("3", 2))
    #expect(socks.folderID == nil)
    #expect(!socks.enabled)
    #expect(socks.rules.map(\.listenPort) == [1080])

    let context = ModelContext(store.container)
    let ledger = try context.fetch(FetchDescriptor<SecretLedgerEntry>())
    #expect(ledger.map(\.ref) == [uuid("6", 1)])
    #expect(ledger.map(\.state) == [.retired])
    #expect(ledger.map(\.createdAt) == [Date(timeIntervalSince1970: 1_700_004_000)])
}

@Test func migratedStoreAcceptsNewFieldsAndReopens() async throws {
    let directory = try copyVersion1Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    do {
        let store = try fixture(in: directory)
        let host = try await store.hosts.get(uuid("3", 3))
        var edit = HostEdit(
            label: host.label, hostname: host.hostname, port: host.port,
            symbol: "bolt", tint: .pink, paletteID: "day", aiTab: .on)
        edit.aiConfirmation = .neverConfirm
        _ = try await store.hosts.update(host.id, edit)
        _ = try await store.hosts.setPinned(true, for: host.id)
        let folder = try await store.folders.get(uuid("F", 1))
        _ = try await store.folders.update(folder.id, FolderEdit(name: folder.name, symbol: folder.symbol, color: .slate))
    }
    let reopened = try fixture(in: directory)
    let host = try await reopened.hosts.get(uuid("3", 3))
    #expect(host.symbol == "bolt")
    #expect(host.tint == .pink)
    #expect(host.paletteID == "day")
    #expect(host.isPinned)
    #expect(host.aiTab == .on)
    #expect(host.aiConfirmation == .neverConfirm)
    #expect(try await reopened.folders.get(uuid("F", 1)).color == .slate)
    #expect(try await reopened.hosts.list(folderID: nil).count == 9)
}

@Test func directoryContainerCreatesTheDirectoryAndKeepsRecords() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("termos-store-directory-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("nested", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
    let id = UUID()
    do {
        let store = try fixture(in: directory)
        _ = try await store.hosts.create(NewHost(id: id, label: "a", hostname: "a.example.com", tint: .teal))
    }
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(storeFileName).path))
    let reopened = try fixture(in: directory)
    #expect(try await reopened.hosts.get(id).tint == .teal)
}
