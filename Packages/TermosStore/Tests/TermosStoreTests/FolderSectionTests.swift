import Foundation
import SwiftData
import Testing

@testable import TermosStore

private struct SectionRig {
    let store: StoreFixture
    let folder: FolderSnapshot
    let other: FolderSnapshot

    init() async throws {
        store = try StoreFixture()
        folder = try await store.folders.create(NewFolder(name: "Production", kind: .hosts))
        other = try await store.folders.create(NewFolder(name: "Staging", kind: .hosts))
    }

    func host(_ label: String, folder: UUID?, section: UUID? = nil) async throws -> HostSnapshot {
        try await store.hosts.create(NewHost(label: label, hostname: "\(label).example.com", folderID: folder, sectionID: section))
    }
}

@Test func sectionsAreCreatedInOrderAndComeWithTheirFolder() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "  Web  ")
    let data = try await rig.store.folders.createSection(in: rig.folder.id, title: "Data")
    #expect(web.title == "Web")
    #expect(!web.isCollapsed)
    #expect(data.sortIndex > web.sortIndex)
    #expect(try await rig.store.folders.get(rig.folder.id).sections.map(\.id) == [web.id, data.id])
    #expect(try await rig.store.folders.get(rig.other.id).sections.isEmpty)

    _ = try await rig.store.folders.reorderSections(in: rig.folder.id, [data.id, web.id])
    #expect(try await rig.store.folders.list(kind: .hosts).first?.sections.map(\.title) == ["Data", "Web"])
    await #expect(throws: StoreError.reorderMismatch) {
        try await rig.store.folders.reorderSections(in: rig.folder.id, [data.id])
    }
}

@Test func sectionsCanBeRenamedAndCollapsed() async throws {
    let rig = try await SectionRig()
    let section = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    #expect(try await rig.store.folders.renameSection(section.id, title: "Front").title == "Front")
    await #expect(throws: StoreError.emptyLabel) { try await rig.store.folders.renameSection(section.id, title: " ") }
    #expect(try await rig.store.folders.setSectionCollapsed(true, for: section.id).isCollapsed)
    let stored = try await rig.store.folders.get(rig.folder.id).sections
    #expect(stored.map(\.title) == ["Front"])
    #expect(stored.map(\.isCollapsed) == [true])
}

@Test func onlyHostFoldersHaveSections() async throws {
    let store = try StoreFixture()
    let forwards = try await store.folders.create(NewFolder(name: "Tunnels", kind: .forwards))
    await #expect(throws: StoreError.folderKindMismatch) {
        try await store.folders.createSection(in: forwards.id, title: "Web")
    }
    await #expect(throws: StoreError.unknownFolder) {
        try await store.folders.createSection(in: UUID(), title: "Web")
    }
}

@Test func aHostBelongsToOneSectionOfItsFolder() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    let foreign = try await rig.store.folders.createSection(in: rig.other.id, title: "Elsewhere")
    let api = try await rig.host("api", folder: rig.folder.id, section: web.id)
    #expect(api.sectionID == web.id)
    #expect(api.sectionTitle == "Web")

    await #expect(throws: StoreError.unknownSection) { try await rig.host("x", folder: rig.folder.id, section: foreign.id) }
    await #expect(throws: StoreError.unknownSection) { try await rig.host("y", folder: nil, section: web.id) }
    await #expect(throws: StoreError.unknownSection) { try await rig.store.hosts.setSection(foreign.id, for: api.id) }
    await #expect(throws: StoreError.unknownSection) { try await rig.store.hosts.setSection(UUID(), for: api.id) }

    #expect(try await rig.store.hosts.setSection(nil, for: api.id).sectionID == nil)
    #expect(try await rig.store.hosts.setSection(web.id, for: api.id).sectionID == web.id)
    var edit = HostEdit(try await rig.store.hosts.get(api.id))
    edit.sectionID = foreign.id
    await #expect(throws: StoreError.unknownSection) { try await rig.store.hosts.update(api.id, edit) }
}

@Test func movingAHostToAnotherFolderClearsItsSection() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    let api = try await rig.host("api", folder: rig.folder.id, section: web.id)

    var moved = HostEdit(api)
    moved.folderID = rig.other.id
    let updated = try await rig.store.hosts.update(api.id, moved)
    #expect(updated.folderID == rig.other.id)
    #expect(updated.sectionID == nil)

    _ = try await rig.store.hosts.update(api.id, HostEdit(updated))
    var back = HostEdit(try await rig.store.hosts.get(api.id))
    back.folderID = rig.folder.id
    back.sectionID = web.id
    #expect(try await rig.store.hosts.update(api.id, back).sectionID == web.id)

    var ungrouped = HostEdit(try await rig.store.hosts.get(api.id))
    ungrouped.folderID = nil
    #expect(try await rig.store.hosts.update(api.id, ungrouped).sectionID == nil)
}

@Test func otherEditsKeepTheSection() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    let api = try await rig.host("api", folder: rig.folder.id, section: web.id)
    var edit = HostEdit(api)
    edit.label = "api-1"
    #expect(try await rig.store.hosts.update(api.id, edit).sectionID == web.id)
    #expect(try await rig.store.hosts.setPinned(true, for: api.id).sectionID == web.id)
}

@Test func deletingASectionKeepsItsHostsInTheFolder() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    let data = try await rig.store.folders.createSection(in: rig.folder.id, title: "Data")
    let api = try await rig.host("api", folder: rig.folder.id, section: web.id)
    let www = try await rig.host("www", folder: rig.folder.id, section: web.id)
    let db = try await rig.host("db", folder: rig.folder.id, section: data.id)

    try await rig.store.folders.deleteSection(web.id)
    let hosts = try await rig.store.hosts.list(folderID: rig.folder.id)
    #expect(Set(hosts.map(\.id)) == [api.id, www.id, db.id])
    #expect(hosts.first { $0.id == api.id }?.sectionID == nil)
    #expect(hosts.first { $0.id == www.id }?.sectionID == nil)
    #expect(hosts.first { $0.id == db.id }?.sectionID == data.id)
    #expect(try await rig.store.folders.get(rig.folder.id).sections.map(\.id) == [data.id])
    await #expect(throws: StoreError.recordNotFound) { try await rig.store.folders.deleteSection(web.id) }
}

@Test func deletingAFolderDeletesItsSectionsButNotItsHosts() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    let api = try await rig.host("api", folder: rig.folder.id, section: web.id)
    try await rig.store.folders.delete(rig.folder.id)
    let host = try await rig.store.hosts.get(api.id)
    #expect(host.folderID == nil)
    #expect(host.sectionID == nil)
    let context = ModelContext(rig.store.container)
    #expect(try context.fetch(FetchDescriptor<FolderSection>()).isEmpty)
}

@Test func aDuplicateKeepsTheSection() async throws {
    let rig = try await SectionRig()
    let web = try await rig.store.folders.createSection(in: rig.folder.id, title: "Web")
    let api = try await rig.host("api", folder: rig.folder.id, section: web.id)
    var copy = HostEdit(api)
    copy.label = "api copy"
    #expect(try await rig.store.hosts.create(NewHost(copy)).sectionID == web.id)
}
