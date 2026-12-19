import Foundation
import TermosDesign
import TermosSFTP
import TermosStore
import Testing

@testable import TermosApp

/// The JSON shape that the first app stage wrote under `LegacyDecorationsMigration.key`.
private struct LegacyPayload: Encodable {
    var hostSymbols: [UUID: String] = [:]
    var pinnedHosts: [UUID] = []
    var hostAIPolicies: [UUID: String] = [:]
    var folderColors: [UUID: String] = [:]
}

@MainActor
@Suite("Record fields", .removesDefaultsSuites)
struct RecordFieldsTests {
    @Test func fallbackStartupPreservesSecretsAndLegacyPreferences() async throws {
        let defaults = makeDefaults()
        let reference = UUID()
        let secrets = OldSecrets(reference: reference)
        let environment = AppEnvironment(
            container: try makeStoreContainer(inMemory: true), secretStore: secrets,
            tokenStore: InMemorySecretStore(), secretStatus: .keychain, recordStatus: .openFailed(nil),
            defaults: defaults)
        let payload = try JSONEncoder().encode(LegacyPayload(pinnedHosts: [UUID()]))
        defaults.set(payload, forKey: LegacyDecorationsMigration.key)

        await environment.start()

        #expect(try secrets.load(reference) == "fixture")
        #expect(defaults.data(forKey: LegacyDecorationsMigration.key) == payload)
    }

    @Test func typedPathsAcceptWindowsDrives() {
        let home = SFTPPath("/C:/Users/milana")
        let current = SFTPPath("/C:/Users/milana/Documents")
        #expect(RemoteBrowserModel.typedPath("D:\\Backups\\2026", home: home, current: current) == "/D:/Backups/2026")
        #expect(RemoteBrowserModel.typedPath("c:/Windows", home: home, current: current) == "/c:/Windows")
        #expect(RemoteBrowserModel.typedPath("E:", home: home, current: current) == "/E:")
        #expect(RemoteBrowserModel.typedPath("sub\\dir", home: home, current: current) == "/C:/Users/milana/Documents/sub/dir")
        #expect(RemoteBrowserModel.typedPath("~\\Desktop", home: home, current: current) == "/C:/Users/milana/Desktop")
        #expect(RemoteBrowserModel.typedPath("/C:/Temp", home: home, current: current) == "/C:/Temp")
        let posixHome = SFTPPath("/home/milana")
        #expect(RemoteBrowserModel.typedPath("C:\\x", home: posixHome, current: posixHome) == "/home/milana/C:\\x")
        #expect(RemoteBrowserModel.typedPath("~/src", home: posixHome, current: nil) == "/home/milana/src")
        #expect(RemoteBrowserModel.isWindowsDrivePath("/C:"))
        #expect(!RemoteBrowserModel.isWindowsDrivePath("/C:x"))
        #expect(!RemoteBrowserModel.isWindowsDrivePath("/home"))
    }

    @Test func osNamesPickTheirGlyph() {
        #expect(Presentation.osGlyph(for: "Windows 11 Pro 24H2") == .windows)
        #expect(Presentation.osGlyph(for: "Windows Server 2022 Datacenter") == .windows)
        #expect(Presentation.osGlyph(for: "Ubuntu 24.04.1 LTS") == .ubuntu)
        #expect(Presentation.osGlyph(for: "macOS 26.1") == .macOS)
        #expect(Presentation.osGlyph(for: "Fedora Linux 41") == .fedora)
        #expect(Presentation.osGlyph(for: "FreeBSD 14.2") == .freeBSD)
        #expect(Presentation.osGlyph(osReleaseID: "endeavouros", idLike: "arch", detectedName: "EndeavourOS") == .arch)
        #expect(Presentation.osGlyph(for: "") == nil)
    }

    @Test func everyColorIsSelectableAndKeepsItsName() throws {
        #expect(Presentation.selectableColors == HostColor.allCases)
        #expect(Presentation.selectableColors.count == 10)
        for color in Presentation.selectableColors {
            let tint = try #require(Presentation.tint(for: color))
            #expect(tint.rawValue == color.rawValue)
            #expect(Presentation.color(tint: tint, id: UUID()) == color)
        }
    }

    @Test func hostSavesPinkAndSlate() async throws {
        let environment = try await makeEnvironment()
        for color in [HostColor.pink, .slate] {
            let editor = HostEditorModel(newIn: nil, environment: environment)
            editor.label = color.rawValue
            editor.hostname = "10.0.0.1"
            editor.color = color
            let saved = try #require(await editor.save())
            #expect(saved.tint?.rawValue == color.rawValue)
            #expect(HostEditorModel(editing: saved, environment: environment).color == color)
        }
    }

    @Test func folderAndForwardKeepAllTenColors() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "a")
        for color in HostColor.allCases {
            let folder = FolderEditorModel(newOf: .hosts, environment: environment)
            folder.name = color.rawValue
            folder.color = color
            let savedFolder = try #require(await folder.save())
            #expect(Presentation.folderColor(savedFolder) == color)

            let forward = ForwardEditorModel(newIn: nil, environment: environment)
            forward.name = color.rawValue
            forward.hostID = host.id
            forward.rules = [.init(bindAddress: "127.0.0.1", listenPort: "8080", destinationHost: "db", destinationPort: "5432")]
            forward.color = color
            let savedForward = try #require(await forward.save())
            #expect(Presentation.color(tint: savedForward.tint, id: savedForward.id) == color)
        }
    }

    @Test func hostEditorKeepsTheAITabOfTheHost() async throws {
        let environment = try await makeEnvironment()
        let created = try await addHost(environment, label: "a")
        var edit = HostEdit(created)
        edit.aiTab = .off
        let host = try await environment.hosts.update(created.id, edit)
        let editor = HostEditorModel(editing: host, environment: environment)
        #expect(editor.aiTab == .off)
        editor.label = "b"
        let saved = try #require(await editor.save())
        #expect(saved.aiTab == .off)
    }

    @Test func savingAStaleHostDraftPreservesCurrentAIPermissions() async throws {
        let environment = try await makeEnvironment()
        let host = try await environment.hosts.create(NewHost(
            label: "before", hostname: "10.0.0.1", aiVisible: true, aiConfirmation: .neverConfirm))
        let editor = HostEditorModel(editing: host, environment: environment)
        _ = try await HostEdit.modify(host.id, in: environment.hosts) {
            $0.aiVisible = false
            $0.aiConfirmation = .alwaysConfirm
        }

        editor.label = "after"
        let saved = try #require(await editor.save())

        #expect(saved.label == "after")
        #expect(!saved.aiVisible)
        #expect(saved.aiConfirmation == .alwaysConfirm)
    }

    @Test func hostSymbolRoundTripsThroughTheStore() async throws {
        let environment = try await makeEnvironment()
        let editor = HostEditorModel(newIn: nil, environment: environment)
        editor.label = "a"
        editor.hostname = "10.0.0.1"
        editor.symbol = .os(.debian)
        let saved = try #require(await editor.save())
        #expect(saved.symbol == "os:debian")
        let reopened = HostEditorModel(editing: saved, environment: environment)
        #expect(reopened.symbol == .os(.debian))
        reopened.symbol = Presentation.defaultHostSymbol
        #expect(try #require(await reopened.save()).symbol == nil)
    }

    @Test func lastSeenShowsRealRelativeTimes() {
        let l = Localizer(language: .english)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(Presentation.lastSeen(nil, now: now, localizer: l) == nil)
        #expect(Presentation.lastSeen(now.addingTimeInterval(-20), now: now, localizer: l) == l(.dateJustNow))
        #expect(Presentation.lastSeen(now.addingTimeInterval(-5 * 60), now: now, localizer: l) == "5 min. ago")
        #expect(Presentation.lastSeen(now.addingTimeInterval(-2 * 3600), now: now, localizer: l) == "2 hr. ago")
        #expect(Presentation.lastSeen(now.addingTimeInterval(-3 * 86_400), now: now, localizer: l) == "3 days ago")
    }

    @Test func sampleDataSeedsTheNewFields() async throws {
        let environment = try AppEnvironment.inMemory(defaults: makeDefaults())
        await SampleData.seed(into: environment)
        await environment.library.reload()
        let library = environment.library

        #expect(library.pinnedHosts.map(\.label) == ["api-eu-1", "edge-proxy", "build-mac", "nas"])
        #expect(library.hosts.allSatisfy { $0.symbol != nil && $0.tint != nil })
        #expect(library.host(library.hosts.first { $0.label == "build-mac" }?.id)?.symbol == "macmini")
        #expect(library.hostFolders.allSatisfy { $0.color != nil })
        #expect(library.forwardFolders.map(\.color) == [.orange])

        let home = HomeViewModel(environment: environment)
        let recents = home.recentHosts
        #expect(recents.map(\.label) == ["k8s-node-2", "grafana", "acme-shop", "ci-runner-03"])
        let now = Date()
        let l = Localizer(language: .english)
        let texts = recents.map { Presentation.lastSeen($0.lastConnectedAt, now: now, localizer: l) }
        #expect(Set(texts.compactMap { $0 }).count == recents.count)
        #expect(!texts.contains(l(.dateJustNow)))
    }

    @Test func legacyAttributesMoveIntoTheStoreOnce() async throws {
        let defaults = makeDefaults()
        let environment = try AppEnvironment.inMemory(defaults: defaults)
        let folder = try await environment.folders.create(NewFolder(name: "Prod", kind: .hosts))
        let first = try await environment.hosts.create(NewHost(label: "a", hostname: "10.0.0.1"))
        let second = try await environment.hosts.create(NewHost(label: "b", hostname: "10.0.0.2"))
        let third = try await environment.hosts.create(NewHost(label: "c", hostname: "10.0.0.3", symbol: "bolt"))
        let gone = UUID()
        let payload = LegacyPayload(
            hostSymbols: [first.id: "os:ubuntu", third.id: "flask", gone: "cloud", second.id: "bad symbol"],
            pinnedHosts: [third.id, gone, first.id],
            hostAIPolicies: [first.id: "autoRun", second.id: "confirmEach", third.id: "followDefault"],
            folderColors: [folder.id: "teal", gone: "pink"]
        )
        defaults.set(try JSONEncoder().encode(payload), forKey: LegacyDecorationsMigration.key)

        await environment.start()

        let a = try await environment.hosts.get(first.id)
        let b = try await environment.hosts.get(second.id)
        let c = try await environment.hosts.get(third.id)
        #expect(a.symbol == "os:ubuntu")
        #expect(a.aiConfirmation == .neverConfirm)
        #expect(b.symbol == nil)
        #expect(b.aiConfirmation == .alwaysConfirm)
        #expect(c.symbol == "bolt")
        #expect(c.aiConfirmation == .followDefault)
        #expect(environment.library.pinnedHosts.map(\.id) == [third.id, first.id])
        #expect(try await environment.folders.get(folder.id).color == .teal)
        #expect(defaults.object(forKey: LegacyDecorationsMigration.key) == nil)
        #expect(try await environment.hosts.list(folderID: nil).count == 3)
        #expect(try await environment.folders.list(kind: nil).count == 1)
    }

    @Test func legacyAttributesStayWhenTheStoreCannotBeWritten() async throws {
        let defaults = makeDefaults()
        let environment = try AppEnvironment.inMemory(defaults: defaults)
        let host = try await environment.hosts.create(NewHost(label: "a", hostname: "10.0.0.1"))
        let data = try JSONEncoder().encode(LegacyPayload(pinnedHosts: [host.id]))
        defaults.set(data, forKey: LegacyDecorationsMigration.key)
        await LegacyDecorationsMigration.run(defaults: defaults, hosts: PinFailingHosts(base: environment.hosts), folders: environment.folders)
        #expect(!(try await environment.hosts.get(host.id).isPinned))
        #expect(defaults.data(forKey: LegacyDecorationsMigration.key) == data)
    }

    @Test func unreadableLegacyAttributesAreDropped() async throws {
        let defaults = makeDefaults()
        defaults.set(Data("not json".utf8), forKey: LegacyDecorationsMigration.key)
        let environment = try await makeEnvironment()
        await LegacyDecorationsMigration.run(defaults: defaults, hosts: environment.hosts, folders: environment.folders)
        #expect(defaults.object(forKey: LegacyDecorationsMigration.key) == nil)
    }

    @Test func startWritesNothingToTheLegacyKey() async throws {
        let defaults = makeDefaults()
        let environment = try AppEnvironment.inMemory(defaults: defaults)
        await SampleData.seed(into: environment)
        await environment.start()
        _ = try await environment.hosts.setPinned(true, for: try #require(environment.library.hosts.first).id)
        await environment.library.reload()
        #expect(defaults.object(forKey: LegacyDecorationsMigration.key) == nil)
    }
}

private struct OldSecrets: SecretStore {
    let storage: InMemorySecretStore

    init(reference: UUID) {
        storage = InMemorySecretStore([reference: "fixture"])
    }

    func save(_ secret: String, ref: UUID) throws -> UUID { try storage.save(secret, ref: ref) }
    func load(_ ref: UUID) throws -> String? { try storage.load(ref) }
    func delete(_ ref: UUID) throws { try storage.delete(ref) }
    func listReferences() throws -> Set<UUID> { try storage.listReferences() }
    func creationDate(of ref: UUID) throws -> Date? { .distantPast }
}

/// Delegates to `base` except that pinning fails, as a store that cannot be written would.
private struct PinFailingHosts: HostRepository {
    let base: any HostRepository

    @StoreActor func list(folderID: UUID?) throws -> [HostSnapshot] { try base.list(folderID: folderID) }
    @StoreActor func get(_ id: UUID) throws -> HostSnapshot { try base.get(id) }
    @StoreActor func create(_ input: NewHost) throws -> HostSnapshot { try base.create(input) }
    @StoreActor func update(_ id: UUID, _ edit: HostEdit) throws -> HostSnapshot { try base.update(id, edit) }
    @StoreActor func delete(_ id: UUID) throws { try base.delete(id) }
    @StoreActor func reorder(_ ids: [UUID]) throws -> [HostSnapshot] { try base.reorder(ids) }
    @StoreActor func markConnected(_ id: UUID) throws -> HostSnapshot { try base.markConnected(id) }
    @StoreActor func setLastConnectedAt(_ date: Date, for id: UUID) throws -> HostSnapshot {
        try base.setLastConnectedAt(date, for: id)
    }
    @StoreActor func setPinned(_ pinned: Bool, for id: UUID) throws -> HostSnapshot { throw StoreError.saveFailed }
    @StoreActor func reorderPinned(_ ids: [UUID]) throws -> [HostSnapshot] { try base.reorderPinned(ids) }
    @StoreActor func recordDetectedOS(_ os: String, for id: UUID) throws -> HostSnapshot {
        try base.recordDetectedOS(os, for: id)
    }
    @StoreActor func setSection(_ sectionID: UUID?, for id: UUID) throws -> HostSnapshot {
        try base.setSection(sectionID, for: id)
    }
    @StoreActor func connectionSecrets(for id: UUID) throws -> HostConnectionSecrets {
        try base.connectionSecrets(for: id)
    }
    @StoreActor func password(for id: UUID) throws -> String? { try base.password(for: id) }
}
