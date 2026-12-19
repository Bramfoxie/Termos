import Foundation
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Folder sections", .removesDefaultsSuites)
struct FolderSectionAppTests {
    @MainActor private struct Rig {
        let environment: AppEnvironment
        let actions: LibraryActions
        let folder: FolderSnapshot
        let web: FolderSectionSnapshot
        let data: FolderSectionSnapshot
        let api: HostSnapshot
        let www: HostSnapshot
        let db: HostSnapshot
        let loose: HostSnapshot

        func model() -> HostsViewModel {
            HostsViewModel(folder: folder.id, environment: environment)
        }

        func host(_ id: UUID) -> HostSnapshot? { environment.library.host(id) }
    }

    /// Folder Production with sections Web (api, www) and Data (db), and loose without a section.
    private static func rig() async throws -> Rig {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "Production")
        let web = try await environment.folders.createSection(in: folder.id, title: "Web")
        let data = try await environment.folders.createSection(in: folder.id, title: "Data")
        let api = try await addHost(environment, label: "api", folder: folder.id)
        let loose = try await addHost(environment, label: "loose", folder: folder.id)
        let www = try await addHost(environment, label: "www", folder: folder.id)
        let db = try await addHost(environment, label: "db", folder: folder.id)
        for (host, section) in [(api, web), (www, web), (db, data)] {
            _ = try await environment.hosts.setSection(section.id, for: host.id)
        }
        await environment.library.reload()
        return Rig(
            environment: environment, actions: LibraryActions(environment: environment), folder: folder,
            web: web, data: data, api: api, www: www, db: db, loose: loose)
    }

    @Test func hostsWithoutASectionComeFirstThenEachSection() async throws {
        let rig = try await Self.rig()
        let groups = rig.model().groups
        #expect(groups.map(\.section?.title) == [nil, "Web", "Data"])
        #expect(groups.map { $0.hosts.map(\.label) } == [["loose"], ["api", "www"], ["db"]])
        #expect(groups.map(\.count) == [1, 2, 1])
    }

    @Test func allHostsAreNeverShownInSections() async throws {
        let rig = try await Self.rig()
        let all = HostsViewModel(folder: nil, environment: rig.environment)
        #expect(!all.showsSections)
        #expect(all.groups.count == 1)
        #expect(all.groups.first?.section == nil)
    }

    @Test func aCollapsedSectionKeepsItsCountButHidesItsHosts() async throws {
        let rig = try await Self.rig()
        await rig.actions.setSectionCollapsed(true, section: rig.web.id)
        let web = try #require(rig.model().groups.first { $0.id == rig.web.id })
        #expect(web.isCollapsed)
        #expect(web.hosts.isEmpty)
        #expect(web.count == 2)
        #expect(rig.environment.library.section(rig.web.id)?.isCollapsed == true)
    }

    @Test func aSearchHidesSectionsWithoutAMatchAndOpensCollapsedOnes() async throws {
        let rig = try await Self.rig()
        await rig.actions.setSectionCollapsed(true, section: rig.web.id)
        let model = rig.model()
        model.searchText = "ww"
        let groups = model.groups
        #expect(groups.map(\.section?.title) == ["Web"])
        #expect(groups.first?.hosts.map(\.label) == ["www"])
        #expect(groups.first?.isCollapsed == false)
        #expect(groups.first?.count == 1)
    }

    @Test func anEmptySectionIsShownUntilASearch() async throws {
        let rig = try await Self.rig()
        let empty = try #require(await rig.actions.createSection(in: rig.folder.id, title: "Spare"))
        let model = rig.model()
        #expect(model.groups.last?.id == empty.id)
        #expect(model.groups.last?.hosts.isEmpty == true)
        model.searchText = "api"
        #expect(!model.groups.contains { $0.id == empty.id })
    }

    @Test func hostsMoveBetweenSectionsFromTheMenu() async throws {
        let rig = try await Self.rig()
        await rig.actions.moveHost(rig.loose.id, toSection: rig.data.id)
        #expect(rig.host(rig.loose.id)?.sectionID == rig.data.id)
        #expect(rig.model().groups.first { $0.id == rig.data.id }?.hosts.map(\.label) == ["db", "loose"])
        await rig.actions.moveHost(rig.loose.id, toSection: nil)
        #expect(rig.host(rig.loose.id)?.sectionID == nil)
    }

    @Test func aHostDroppedBeforeAHostOfAnotherSectionTakesItsPlace() async throws {
        let rig = try await Self.rig()
        await rig.actions.moveHost(rig.db.id, toSection: rig.web.id, before: rig.www.id)
        #expect(rig.model().groups.first { $0.id == rig.web.id }?.hosts.map(\.label) == ["api", "db", "www"])
        #expect(rig.model().groups.contains { $0.id == rig.data.id && $0.hosts.isEmpty })
    }

    @Test func movingAHostToAnotherFolderClearsItsSection() async throws {
        let rig = try await Self.rig()
        let other = try await addFolder(rig.environment, name: "Staging")
        await rig.actions.moveHost(rig.api.id, toFolder: other.id)
        #expect(rig.actions.failure == nil)
        #expect(rig.host(rig.api.id)?.folderID == other.id)
        #expect(rig.host(rig.api.id)?.sectionID == nil)
    }

    @Test func sectionsReorderAndDeleteWithoutLosingHosts() async throws {
        let rig = try await Self.rig()
        await rig.actions.stepSection(rig.data.id, by: -1, in: rig.folder.id)
        #expect(rig.model().sections.map(\.title) == ["Data", "Web"])
        await rig.actions.moveSection(rig.data.id, before: nil, in: rig.folder.id)
        #expect(rig.model().sections.map(\.title) == ["Web", "Data"])

        await rig.actions.deleteSection(rig.web.id)
        #expect(rig.model().sections.map(\.title) == ["Data"])
        #expect(Set(rig.model().members.map(\.id)) == [rig.api.id, rig.www.id, rig.db.id, rig.loose.id])
        #expect(rig.model().groups.first?.hosts.map(\.label) == ["api", "loose", "www"])
    }

    @Test func aNewSectionOpensForRenamingAndAnEmptyTitleKeepsTheOldOne() async throws {
        let rig = try await Self.rig()
        let model = rig.model()
        await model.newSection(title: "New section", actions: rig.actions)
        let created = try #require(model.sections.last)
        #expect(created.title == "New section")
        #expect(model.renamingSection == created.id)

        await model.finishRenaming(created.id, title: "   ", actions: rig.actions)
        #expect(model.renamingSection == nil)
        #expect(model.sections.last?.title == "New section")
        #expect(rig.actions.failure == nil)

        await model.finishRenaming(created.id, title: "  Queues ", actions: rig.actions)
        #expect(model.sections.last?.title == "Queues")
    }

    @Test func theEditorOffersTheSectionsOfItsFolder() async throws {
        let rig = try await Self.rig()
        let editor = HostEditorModel(editing: try #require(rig.host(rig.api.id)), environment: rig.environment)
        #expect(editor.sections.map(\.title) == ["Web", "Data"])
        #expect(editor.sectionID == rig.web.id)

        editor.sectionID = rig.data.id
        #expect(try #require(await editor.save()).sectionID == rig.data.id)

        let other = try await addFolder(rig.environment, name: "Staging")
        let moving = HostEditorModel(editing: try #require(rig.host(rig.api.id)), environment: rig.environment)
        moving.folderID = other.id
        #expect(moving.sectionID == nil)
        #expect(moving.sections.isEmpty)
        let saved = try #require(await moving.save())
        #expect(saved.folderID == other.id)
        #expect(saved.sectionID == nil)
    }

    @Test func aNewHostCanStartInASection() async throws {
        let rig = try await Self.rig()
        let editor = HostEditorModel(newIn: rig.folder.id, environment: rig.environment)
        editor.label = "cache"
        editor.hostname = "10.0.0.9"
        editor.sectionID = rig.data.id
        #expect(try #require(await editor.save()).sectionID == rig.data.id)
    }

    @Test func dropsTellHostsFromSectionHeadings() {
        let host = UUID()
        let section = UUID()
        #expect(HostListDrop(LibraryItemReference.host(host).payload) == .host(host))
        #expect(HostListDrop(SectionReference(id: section).payload) == .section(section))
        #expect(HostListDrop(LibraryItemReference.folder(host).payload) == nil)
        #expect(HostListDrop("termos-section:nope") == nil)
        #expect(HostListDrop("plain text") == nil)
        #expect(LibraryItemReference(payload: SectionReference(id: section).payload) == nil)
    }
}
