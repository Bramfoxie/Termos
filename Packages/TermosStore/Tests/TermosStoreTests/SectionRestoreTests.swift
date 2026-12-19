import Foundation
import SwiftData
import Testing
@testable import TermosStore

@StoreActor
@Test func aRestoreBringsBackSectionsAndTheSectionsOfHosts() throws {
    let source = try StoreFixture()
    let folder = try source.folders.create(NewFolder(name: "Production", kind: .hosts))
    let web = try source.folders.createSection(in: folder.id, title: "Web")
    let data = try source.folders.createSection(in: folder.id, title: "Data")
    _ = try source.folders.setSectionCollapsed(true, for: data.id)
    let api = try source.hosts.create(NewHost(label: "api", hostname: "api.test", folderID: folder.id, sectionID: web.id))
    let db = try source.hosts.create(NewHost(label: "db", hostname: "db.test", folderID: folder.id, sectionID: data.id))
    let loose = try source.hosts.create(NewHost(label: "loose", hostname: "loose.test", folderID: folder.id))
    let archive = try LiveLibraryArchiveRepository(container: source.container).snapshot()

    let target = try StoreFixture()
    let repository = LiveLibraryArchiveRepository(container: target.container)
    try repository.restore(archive, secrets: ArchiveSecrets(), in: target.secrets)
    let restored = try target.folders.get(folder.id)
    #expect(restored.sections == [web, try source.folders.get(folder.id).sections[1]])
    #expect(restored.sections.map(\.isCollapsed) == [false, true])
    #expect(try target.hosts.get(api.id).sectionID == web.id)
    #expect(try target.hosts.get(db.id).sectionID == data.id)
    #expect(try target.hosts.get(loose.id).sectionID == nil)
    #expect(try repository.snapshot().folders == archive.folders)
}

@StoreActor
@Test func aRestoredFolderLosesSectionsItsRecordLacksButKeepsTheirHosts() throws {
    let target = try StoreFixture()
    let folder = try target.folders.create(NewFolder(name: "Production", kind: .hosts))
    let local = try target.folders.createSection(in: folder.id, title: "Local")
    let localHost = try target.hosts.create(NewHost(label: "mine", hostname: "mine.test", folderID: folder.id, sectionID: local.id))
    let record = try target.folders.get(folder.id)
    let incoming = FolderSectionSnapshot(id: UUID(), title: "Incoming", sortIndex: 0, createdAt: .now)
    let replaced = FolderSnapshot(
        id: record.id, name: record.name, symbol: record.symbol, kind: .hosts, sortIndex: record.sortIndex,
        createdAt: record.createdAt, sections: [incoming])

    try LiveLibraryArchiveRepository(container: target.container)
        .restore(LibraryArchive(folders: [replaced]), secrets: ArchiveSecrets(), in: target.secrets)
    #expect(try target.folders.get(folder.id).sections.map(\.id) == [incoming.id])
    let host = try target.hosts.get(localHost.id)
    #expect(host.folderID == folder.id)
    #expect(host.sectionID == nil)
}

@StoreActor
@Test func aRestoredHostWhoseSectionIsNotInItsFolderGetsNoSection() throws {
    let target = try StoreFixture()
    let folder = try target.folders.create(NewFolder(name: "Production", kind: .hosts))
    let kept = try target.folders.createSection(in: folder.id, title: "Kept")
    let host = HostSnapshot(
        id: UUID(), label: "new", hostname: "new.test", port: 22, folderID: folder.id, folderName: nil,
        sectionID: UUID(), sectionTitle: "Only in the file", jumpHostID: nil, jumpHostLabel: nil, tint: nil,
        paletteID: nil, fontFamily: nil, fontSize: nil, startupCommand: "", aiVisible: false, detectedOS: "",
        sortIndex: 0, createdAt: .now, lastConnectedAt: nil)
    try LiveLibraryArchiveRepository(container: target.container)
        .restore(LibraryArchive(hosts: [host]), secrets: ArchiveSecrets(), in: target.secrets)
    #expect(try target.hosts.get(host.id).sectionID == nil)
    #expect(try target.folders.get(folder.id).sections == [kept])
}

@Test func aFolderRecordWithoutSectionsDecodes() throws {
    let json = #"{"id":"F0000000-0000-0000-0000-000000000001","name":"Old","symbol":"folder","kind":0,"sortIndex":0,"createdAt":0}"#
    let folder = try JSONDecoder().decode(FolderSnapshot.self, from: Data(json.utf8))
    #expect(folder.sections.isEmpty)
    let section = FolderSectionSnapshot(id: UUID(), title: "Web", sortIndex: 1, isCollapsed: true, createdAt: Date(timeIntervalSince1970: 5))
    let withSections = FolderSnapshot(
        id: folder.id, name: "New", symbol: "folder", kind: .hosts, sortIndex: 0, createdAt: .now, sections: [section])
    #expect(try JSONDecoder().decode(FolderSnapshot.self, from: JSONEncoder().encode(withSections)) == withSections)
}
