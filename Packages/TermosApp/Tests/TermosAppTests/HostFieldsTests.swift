import Foundation
import TermosAI
import TermosDesign
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Host fields", .removesDefaultsSuites)
struct HostFieldsTests {
    private struct Fixture {
        let environment: AppEnvironment
        /// Every stored field differs from a host saved with the defaults.
        let host: HostSnapshot
        let plain: HostSnapshot

        func stored() async throws -> HostSnapshot {
            try await environment.hosts.get(host.id)
        }
    }

    private static func makeFixture() async throws -> Fixture {
        let environment = try await makeEnvironment()
        let plain = try await addHost(environment, label: "plain", hostname: "10.0.0.1")
        let jump = try await addHost(environment, label: "jump", hostname: "10.0.0.2")
        var jumpEdit = HostEdit(jump)
        jumpEdit.aiVisible = true
        _ = try await environment.hosts.update(jump.id, jumpEdit)
        _ = try await environment.hosts.setPinned(true, for: jump.id)
        let folder = try await addFolder(environment, name: "Prod")
        let key = try await addKey(environment, name: "ops")
        let section = try await environment.folders.createSection(in: folder.id, title: "Web")
        let created = try await environment.hosts.create(NewHost(
            label: "full", hostname: "10.0.0.3", port: 2222, folderID: folder.id, sectionID: section.id, username: "root",
            authMethod: .key, keyID: key.id, jumpHostID: jump.id, symbol: "os:debian", tint: .pink, paletteID: "night",
            fontFamily: "Menlo", fontSize: 17, startupCommand: "tmux attach", aiVisible: true,
            aiConfirmation: .neverConfirm, aiTab: .off))
        _ = try await environment.hosts.setPinned(true, for: created.id)
        _ = try await environment.hosts.recordDetectedOS("Debian 13", for: created.id)
        let host = try await environment.hosts.setLastConnectedAt(Date(timeIntervalSince1970: 86_400), for: created.id)
        await environment.library.reload()
        return Fixture(environment: environment, host: host, plain: try await environment.hosts.get(plain.id))
    }

    private static func directory(_ environment: AppEnvironment) -> AIStoreDirectory {
        AIStoreDirectory(
            hosts: environment.hosts, folders: environment.folders,
            forwards: environment.forwards, defaults: AIPolicyDefaults(),
            recorder: AIActivityRecorder(log: AIActivityLog()), approveDeletion: { _ in false }, changed: {})
    }

    @Test func theFixtureSetsEveryField() async throws {
        let fixture = try await Self.makeFixture()
        let plain = Dictionary(uniqueKeysWithValues: Mirror(reflecting: fixture.plain).children.map {
            ($0.label ?? "", Self.text($0.value))
        })
        // A saved password needs method password, which excludes the key the fixture logs in with.
        for child in Mirror(reflecting: fixture.host).children where child.label != "hasPassword" {
            let name = child.label ?? ""
            #expect(Self.text(child.value) != plain[name], "\(name) has its default value")
        }
    }

    /// A date's description drops the fraction of the second.
    private static func text(_ value: Any) -> String {
        String(describing: (value as? Date)?.timeIntervalSinceReferenceDate ?? value)
    }

    @Test func savingAnUntouchedEditorKeepsEveryField() async throws {
        let fixture = try await Self.makeFixture()
        let editor = HostEditorModel(editing: fixture.host, environment: fixture.environment)
        #expect(await editor.save() == fixture.host)
    }

    @Test func savingAnUntouchedEditorKeepsTheSavedPassword() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "db", username: "admin", authMethod: .password, password: "pw")
        let editor = HostEditorModel(editing: host, environment: environment)
        let saved = try #require(await editor.save())
        #expect(saved.authMethod == .password && saved.hasPassword && saved.username == "admin")
        #expect(try await environment.hosts.password(for: host.id) == "pw")
    }

    @Test func agentEditsWithoutChangesKeepEveryField() async throws {
        let fixture = try await Self.makeFixture()
        let directory = Self.directory(fixture.environment)

        _ = try await directory.updateHost(id: fixture.host.id, edit: AIHostEdit())
        #expect(try await fixture.stored() == fixture.host)

        _ = try await directory.moveHost(id: fixture.host.id, group: .unchanged, section: .unchanged)
        #expect(try await fixture.stored() == fixture.host)
    }

    @Test func agentsMoveHostsBetweenSectionsOfTheirGroup() async throws {
        let fixture = try await Self.makeFixture()
        let directory = Self.directory(fixture.environment)
        let folder = try #require(fixture.host.folderID)
        let data = try await fixture.environment.folders.createSection(in: folder, title: "Data")
        let other = try await addFolder(fixture.environment, name: "Other")
        let foreign = try await fixture.environment.folders.createSection(in: other.id, title: "Elsewhere")

        let moved = try await directory.moveHost(id: fixture.host.id, group: .unchanged, section: .section(data.id))
        guard case .updated(let host) = moved else { Issue.record("\(moved)"); return }
        #expect(host.sectionID == data.id)
        #expect(host.sectionName == "Data")
        #expect(try await fixture.stored().sectionID == data.id)

        let refused = try await directory.moveHost(id: fixture.host.id, group: .unchanged, section: .section(foreign.id))
        #expect(refused == .sectionNotFound)
        #expect(try await fixture.stored().sectionID == data.id)

        let groups = try await directory.listGroups()
        #expect(groups.first { $0.id == folder }?.sections.map(\.name) == ["Web", "Data"])

        _ = try await directory.updateHost(id: fixture.host.id, edit: AIHostEdit(section: .clear))
        #expect(try await fixture.stored().sectionID == nil)
        #expect(try await fixture.stored().folderID == folder)
    }

    @Test func removingAGroupChangesOnlyTheFolder() async throws {
        let fixture = try await Self.makeFixture()
        let folder = try #require(fixture.host.folderID)

        #expect(try await Self.directory(fixture.environment).deleteGroup(id: folder))

        var expected = HostEdit(fixture.host)
        expected.folderID = nil
        expected.sectionID = nil
        #expect(HostEdit(try await fixture.stored()) == expected)
    }

    @Test func recordEditsWithoutChangesKeepEveryField() async throws {
        let fixture = try await Self.makeFixture()
        let model = AIAccessModel(environment: fixture.environment)

        _ = try await HostEdit.modify(fixture.host.id, in: fixture.environment.hosts) { _ in }
        await model.setVisible(true, host: fixture.host.id)
        await model.setConfirmation(.neverConfirm, host: fixture.host.id)
        await model.setTab(.off, host: fixture.host.id)

        #expect(model.policyError == nil)
        #expect(try await fixture.stored() == fixture.host)
    }

    @Test func aDuplicateCarriesEveryEditableField() async throws {
        let fixture = try await Self.makeFixture()

        let copy = try #require(await LibraryActions(environment: fixture.environment)
            .duplicateHost(fixture.host, label: "copy"))

        var expected = HostEdit(fixture.host)
        expected.label = "copy"
        #expect(HostEdit(copy) == expected)
    }
}
