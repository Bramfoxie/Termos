import Foundation
import SwiftData
import Testing

@testable import TermosStore

private func uuid(_ prefix: String, _ index: Int) -> UUID {
    UUID(uuidString: "\(prefix)0000000-0000-0000-0000-00000000000\(index)")!
}

/// A copy of the version 2 store file in a new directory. The file was written by the code of
/// schema version 2 and holds 6 hosts, 3 folders, 3 identities, 3 forwards and 2 ledger entries.
func copyVersion2Store() throws -> URL {
    let source = try #require(Bundle.module.url(forResource: "Fixtures/store-v2/Termos", withExtension: "store"))
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("termos-store-v2-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: directory.appendingPathComponent(storeFileName))
    return directory
}

private func fixture(in directory: URL) throws -> StoreFixture {
    try StoreFixture(container: makeStoreContainer(directory: directory))
}

@Test func version2StoreKeepsEveryHostField() async throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try fixture(in: directory)
    let hosts = try await store.hosts.list(folderID: nil)
    #expect(hosts.map(\.label) == (0..<6).map { "host-\($0)" })
    let tints: [TintName?] = [.blue, nil, .green, .violet, .amber, nil]
    let identities: [UUID?] = [uuid("1", 1), uuid("1", 2), uuid("1", 3), nil, uuid("1", 1), nil]
    for (index, host) in hosts.enumerated() {
        #expect(host.id == uuid("3", index))
        #expect(host.hostname == (index == 5 ? "nas.example.net" : "192.0.2.\(index + 10)"))
        #expect(host.port == 22 + index)
        #expect(host.folderID == (index < 3 ? uuid("F", 1) : (index < 5 ? uuid("F", 2) : nil)))
        #expect(host.identityID == identities[index])
        #expect(host.usernameOverride == (index == 3 ? "root" : ""))
        #expect(host.jumpHostID == (index == 1 ? uuid("3", 0) : nil))
        #expect(host.symbol == (index == 0 ? "bolt" : nil))
        #expect(host.tint == tints[index])
        #expect(host.paletteID == (index == 1 ? "night" : nil))
        #expect(host.fontFamily == (index == 2 ? "Menlo" : nil))
        #expect(host.fontSize == (index == 2 ? 13 : nil))
        #expect(host.startupCommand == (index == 0 ? "tmux new -A -s main" : ""))
        #expect(host.aiVisible == (index % 2 == 0))
        #expect(host.aiConfirmation == (index == 4 ? .neverConfirm : .followDefault))
        #expect(host.aiTab == (index == 4 ? .on : .followDefault))
        #expect(host.isPinned == (index == 1 || index == 4))
        #expect(host.detectedOS == (index == 0 ? "Debian 13" : ""))
        #expect(host.sortIndex == index)
        #expect(host.createdAt == Date(timeIntervalSince1970: 1_710_001_000 + Double(index)))
        #expect(host.lastConnectedAt == (index == 2 ? Date(timeIntervalSince1970: 1_710_002_000) : nil))
    }
    #expect(try await store.hosts.list(folderID: nil).filter(\.isPinned).sorted { $0.pinOrder < $1.pinOrder }.map(\.id) == [uuid("3", 4), uuid("3", 1)])
}

@Test func version2StoreKeepsFoldersIdentitiesForwardsAndLedger() async throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try fixture(in: directory)

    let folders = try await store.folders.list(kind: nil)
    #expect(folders.map(\.name) == ["Production", "Homelab", "Tunnels"])
    #expect(folders.map(\.symbol) == ["server.rack", "house.fill", "arrow.left.arrow.right"])
    #expect(folders.map(\.color) == [.coral, nil, .teal])
    #expect(folders.map(\.kind) == [.hosts, .hosts, .forwards])

    let identities = try await store.identities.list()
    #expect(identities.map(\.name) == ["deploy", "admin", "agent"])
    #expect(identities.map(\.kind) == [.key, .password, .agent])
    #expect(identities.map(\.hasSecret) == [true, true, false])
    #expect(identities.map(\.hasPassphrase) == [true, false, false])
    #expect(identities[0].publicKeyFingerprint == "SHA256:fixture")
    #expect(identities[0].keyType == "ED25519")
    #expect(identities[2].username == "ops")

    let forwards = try await store.forwards.list(folderID: nil)
    #expect(forwards.map(\.name) == ["Postgres", "SOCKS", "Webhook"])
    #expect(forwards.map(\.kind) == [.local, .dynamic, .remote])
    #expect(forwards.map(\.hostID) == [uuid("3", 0), uuid("3", 5), uuid("3", 2)])
    #expect(forwards.map(\.folderID) == [uuid("F", 3), nil, uuid("F", 3)])
    #expect(forwards.map(\.enabled) == [true, false, true])
    #expect(forwards.map(\.autoStart) == [.always, .never, .followGlobal])
    #expect(forwards.map(\.tint) == [.teal, nil, .orange])
    #expect(forwards.allSatisfy { !$0.rulesCorrupt })
    #expect(forwards[0].rules == [ForwardRule(
        id: uuid("5", 1), bindAddress: "127.0.0.1", listenPort: 15432, destinationHost: "10.0.6.20", destinationPort: 5432)])
    #expect(forwards[2].rules.map(\.listenPort) == [8080, 8081])
    #expect(forwards[0].lastConnectedAt == Date(timeIntervalSince1970: 1_710_003_500))

    let context = ModelContext(store.container)
    let ledger = try context.fetch(FetchDescriptor<SecretLedgerEntry>()).sorted { $0.createdAt < $1.createdAt }
    #expect(ledger.map(\.ref) == [uuid("6", 1), uuid("6", 2)])
    #expect(ledger.map(\.state) == [.retired, .staged])
}

@Test func version2StoreGainsRoutesAndKeepsThemAfterReopening() async throws {
    let directory = try copyVersion2Store()
    defer { try? FileManager.default.removeItem(at: directory) }
    do {
        let store = try fixture(in: directory)
        #expect(try await store.routes.list().isEmpty)
        _ = try await store.routes.create([
            NewNetworkRoute(name: "NAS", destinationKind: .host, hostID: uuid("3", 5), via: .interface,
                            interface: RouteInterfaceIdentity(name: "utun4", kind: "vpn", networks: ["10.8.0.2/24"])),
            NewNetworkRoute(destinationKind: .address, address: "198.51.100.0/24", via: .direct),
        ])
    }
    let reopened = try fixture(in: directory)
    let routes = try await reopened.routes.list()
    #expect(routes.map(\.name) == ["NAS", ""])
    #expect(routes[0].hostLabel == "host-5")
    #expect(routes[0].interface?.networks == ["10.8.0.2/24"])
    #expect(try await reopened.hosts.list(folderID: nil).count == 6)
    #expect(try await reopened.forwards.list(folderID: nil).count == 3)
    try await reopened.hosts.delete(uuid("3", 5))
    #expect(try await reopened.routes.list().map(\.address) == ["198.51.100.0/24"])
    #expect(try await reopened.forwards.list(folderID: nil).map(\.name) == ["Postgres", "Webhook"])
}
