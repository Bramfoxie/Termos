import Foundation
import TermosDesign
import TermosStore
import Testing

@testable import TermosApp

@MainActor
@Suite("Hosts", .removesDefaultsSuites)
struct HostLibraryTests {
    @Test func createsAHostWithEveryField() async throws {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "Production")
        let key = try await addKey(environment, name: "deploy")
        let jump = try await addHost(environment, label: "edge-proxy", hostname: "edge.example.com")
        let editor = HostEditorModel(newIn: folder.id, environment: environment)
        editor.label = "api-eu-1"
        editor.hostname = "10.0.4.12"
        editor.portText = "2222"
        editor.color = .teal
        editor.symbol = .bolt
        editor.jumpHostID = jump.id
        editor.username = "root"
        editor.authMethod = .key
        editor.keyID = key.id
        editor.palette = .night
        editor.fontFamily = "Menlo"
        editor.fontSizeText = "14 pt"
        editor.startupCommand = "tmux attach"
        editor.aiVisible = true
        editor.aiConfirmation = .neverConfirm
        editor.aiTab = .off

        let saved = try #require(await editor.save())
        #expect(saved.label == "api-eu-1")
        #expect(saved.port == 2222)
        #expect(saved.folderID == folder.id)
        #expect(saved.jumpHostID == jump.id)
        #expect(saved.authMethod == .key)
        #expect(saved.keyID == key.id)
        #expect(saved.username == "root")
        #expect(saved.paletteID == TerminalPaletteChoice.night.identifier)
        #expect(saved.fontFamily == "Menlo")
        #expect(saved.fontSize == 14)
        #expect(saved.startupCommand == "tmux attach")
        #expect(saved.aiVisible)
        #expect(Presentation.color(tint: saved.tint, id: saved.id) == .teal)
        #expect(saved.symbol == "bolt")
        #expect(saved.aiConfirmation == .neverConfirm)
        #expect(saved.aiTab == .off)
        #expect(environment.library.host(saved.id) != nil)
    }

    @Test func editKeepsAndChangesFields() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "grafana", hostname: "metrics.example.com")
        let editor = HostEditorModel(editing: host, environment: environment)
        #expect(editor.label == "grafana")
        #expect(editor.fontSizeText.isEmpty)
        editor.label = "grafana-2"
        editor.fontSizeText = ""
        let saved = try #require(await editor.save())
        #expect(saved.label == "grafana-2")
        #expect(saved.hostname == "metrics.example.com")
        #expect(saved.fontSize == nil)
        #expect(environment.library.hosts.count == 1)
    }

    @Test func aKeyPickedForTheOldAddressIsNotSavedWithANewOne() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "app", hostname: "10.0.0.2")
        let key = try await addKey(environment, name: "deploy")
        let editor = HostEditorModel(editing: host, environment: environment)
        editor.authMethod = .key
        editor.keyID = key.id
        var moved = HostEdit(host)
        moved.hostname = "203.0.113.9"
        _ = try await environment.hosts.update(host.id, moved)

        #expect(await editor.save() == nil)
        #expect(try await environment.hosts.get(host.id).keyID == nil)
        #expect(editor.hostname == "203.0.113.9")
        #expect(editor.keyID == key.id)
        #expect(editor.endpointChangedElsewhere)

        let saved = try #require(await editor.save())
        #expect(saved.hostname == "203.0.113.9")
        #expect(saved.keyID == key.id)
    }

    @Test func aPasswordTypedForTheOldAddressIsNotSavedWithANewOne() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "app", hostname: "10.0.0.2", authMethod: .password)
        let editor = HostEditorModel(editing: host, environment: environment)
        editor.newPassword = "typed for 10.0.0.2"
        var moved = HostEdit(host)
        moved.hostname = "203.0.113.9"
        _ = try await environment.hosts.update(host.id, moved)

        #expect(await editor.save() == nil)
        #expect(try await environment.hosts.password(for: host.id) == nil)
        #expect(editor.endpointChangedElsewhere)
        #expect(editor.newPassword == "typed for 10.0.0.2")

        _ = try #require(await editor.save())
        #expect(try await environment.hosts.password(for: host.id) == "typed for 10.0.0.2")
        #expect(editor.newPassword.isEmpty)
        #expect(editor.hasSavedPassword)
    }

    @Test func thePasswordIsSetAndRemovedFromTheEditor() async throws {
        let environment = try await makeEnvironment()
        let editor = HostEditorModel(newIn: nil, environment: environment)
        editor.label = "db"
        editor.hostname = "10.0.0.5"
        editor.authMethod = .password
        editor.newPassword = "first"
        let saved = try #require(await editor.save())
        #expect(saved.hasPassword)
        #expect(try await environment.hosts.password(for: saved.id) == "first")

        let edit = HostEditorModel(editing: saved, environment: environment)
        #expect(edit.hasSavedPassword)
        edit.removesSavedPassword = true
        let removed = try #require(await edit.save())
        #expect(!removed.hasPassword)
        #expect(removed.authMethod == .password)
        #expect(try await environment.hosts.password(for: saved.id) == nil)
    }

    @Test func aRemovalUndoneBeforeSaveKeepsThePassword() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "db", authMethod: .password, password: "kept")
        let edit = HostEditorModel(editing: host, environment: environment)
        edit.removesSavedPassword = true
        #expect(edit.isRemovingSavedPassword)
        #expect(!edit.hasSavedPassword)
        edit.removesSavedPassword = false
        #expect(!edit.isRemovingSavedPassword)
        let saved = try #require(await edit.save())
        #expect(saved.hasPassword)
        #expect(try await environment.hosts.password(for: host.id) == "kept")

        let replace = HostEditorModel(editing: saved, environment: environment)
        replace.removesSavedPassword = true
        replace.newPassword = "typed"
        #expect(!replace.isRemovingSavedPassword)
        _ = try #require(await replace.save())
        #expect(try await environment.hosts.password(for: host.id) == "typed")
    }

    @Test func aKeyMethodWithoutAKeyIsRefused() async throws {
        let environment = try await makeEnvironment()
        let editor = HostEditorModel(newIn: nil, environment: environment)
        editor.label = "db"
        editor.hostname = "10.0.0.5"
        editor.authMethod = .key
        #expect(await editor.save() == nil)
        #expect(editor.error(.key) == .unknownKey)
        editor.showFirstError()
        #expect(editor.tab == .login)
    }

    @Test func anEditThatLeavesTheLoginAloneKeepsAnAddressChangedElsewhere() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "app", hostname: "10.0.0.2")
        let editor = HostEditorModel(editing: host, environment: environment)
        editor.label = "app-2"
        var moved = HostEdit(host)
        moved.hostname = "203.0.113.9"
        _ = try await environment.hosts.update(host.id, moved)

        let saved = try #require(await editor.save())
        #expect(saved.label == "app-2")
        #expect(saved.hostname == "203.0.113.9")
    }

    @Test func aFailedSaveShowsTheFirstTabWithAnError() async throws {
        let environment = try await makeEnvironment()
        let editor = HostEditorModel(newIn: nil, environment: environment)
        editor.label = "api-eu-1"
        editor.hostname = "10.0.4.12"
        editor.tab = .ai
        editor.username = "a\u{7}b"
        editor.fontSizeText = "200"
        #expect(await editor.save() == nil)
        editor.showFirstError()
        #expect(editor.tab == .login)

        editor.username = ""
        #expect(await editor.save() == nil)
        editor.showFirstError()
        #expect(editor.tab == .terminal)

        editor.fontSizeText = ""
        editor.hostname = ""
        editor.tab = .terminal
        #expect(await editor.save() == nil)
        editor.showFirstError()
        #expect(editor.tab == .general)
    }

    @Test func everyFieldErrorHasATab() {
        let fields: [HostEditorModel.Field] = [.name, .address, .port, .folder, .jumpHost, .username, .key, .password, .fontSize]
        #expect(fields.map(HostEditorModel.tab(for:)) == [.general, .general, .general, .general, .general, .login, .login, .login, .terminal])
        #expect(HostEditorModel.tab(for: .general) == nil)
    }

    @Test func arrowsStepThroughTheEditorTabsAndStopAtTheEnds() async throws {
        let environment = try await makeEnvironment()
        let editor = HostEditorModel(newIn: nil, environment: environment)
        #expect(editor.tab == .general)
        editor.moveTab(by: -1)
        #expect(editor.tab == .general)
        editor.moveTab(by: 1)
        #expect(editor.tab == .login)
        for _ in 0..<10 { editor.moveTab(by: 1) }
        #expect(editor.tab == .advanced)
    }

    @Test func launchScreensOpenEveryEditorTab() {
        let screens = HostEditorModel.Tab.allCases.compactMap { tab in
            LaunchScreen.allCases.first { $0.hostEditorTab == tab }
        }
        #expect(screens == [.hostEditor, .hostEditorLogin, .hostEditorAppearance, .hostEditorTerminal, .hostEditorAI, .hostEditorAdvanced])
    }

    @Test func validationReportsEachField() async throws {
        let environment = try await makeEnvironment()
        let editor = HostEditorModel(newIn: nil, environment: environment)
        editor.label = "  "
        editor.hostname = "bad host name"
        editor.portText = "99999"
        editor.username = "a\u{7}b"
        editor.fontSizeText = "200"
        #expect(await editor.save() == nil)
        #expect(editor.error(.name) == .emptyLabel)
        #expect(editor.error(.address) == .invalidHostname)
        #expect(editor.error(.port) == .invalidPort)
        #expect(editor.error(.username) == .invalidUsername)
        #expect(editor.error(.fontSize) == .invalidFontSize)
        #expect(environment.library.hosts.isEmpty)

        editor.label = "ok"
        #expect(editor.error(.name) == nil)
        #expect(editor.error(.address) == .invalidHostname)
        editor.hostname = "ok.example.com"
        editor.portText = "22"
        editor.username = ""
        editor.fontSizeText = "12,5"
        #expect(editor.validate())
        #expect(editor.parsedFontSize == .some(12.5))
    }

    @Test func jumpHostCyclesAreRejected() async throws {
        let environment = try await makeEnvironment()
        let a = try await addHost(environment, label: "a")
        let b = try await addHost(environment, label: "b", jumpHost: a.id)
        let c = try await addHost(environment, label: "c", jumpHost: b.id)
        let editor = HostEditorModel(editing: a, environment: environment)
        #expect(!editor.jumpHostCandidates.contains { $0.id == a.id })
        #expect(!editor.jumpHostCandidates.contains { $0.id == b.id })
        #expect(!editor.jumpHostCandidates.contains { $0.id == c.id })
        editor.jumpHostID = c.id
        #expect(await editor.save() == nil)
        #expect(editor.error(.jumpHost) == .jumpHostCycle)

        let fresh = HostEditorModel(newIn: nil, environment: environment)
        #expect(Set(fresh.jumpHostCandidates.map(\.id)) == [a.id, b.id, c.id])
    }

    @Test func duplicateCopiesHostSettings() async throws {
        let environment = try await makeEnvironment()
        let created = try await addHost(environment, label: "nas", hostname: "192.168.1.40")
        var edit = HostEdit(created)
        edit.symbol = "externaldrive"
        edit.aiConfirmation = .alwaysConfirm
        edit.aiTab = .on
        let host = try await environment.hosts.update(created.id, edit)
        let actions = LibraryActions(environment: environment)
        let copy = try #require(await actions.duplicateHost(host, label: "nas copy"))
        #expect(copy.id != host.id)
        #expect(copy.label == "nas copy")
        #expect(copy.hostname == host.hostname)
        #expect(copy.symbol == "externaldrive")
        #expect(copy.aiConfirmation == .alwaysConfirm)
        #expect(copy.aiTab == .on)
        #expect(!copy.isPinned)
        #expect(environment.library.hosts.count == 2)
    }

    @Test func aDuplicateKeepsTheLoginButNotThePassword() async throws {
        let environment = try await makeEnvironment()
        let key = try await addKey(environment, name: "deploy")
        let keyHost = try await addHost(environment, label: "api", username: "deploy", key: key.id)
        let passwordHost = try await addHost(environment, label: "db", username: "admin", authMethod: .password, password: "secret")
        let actions = LibraryActions(environment: environment)

        let keyCopy = try #require(await actions.duplicateHost(keyHost, label: "api copy"))
        #expect(keyCopy.username == "deploy")
        #expect(keyCopy.authMethod == .key)
        #expect(keyCopy.keyID == key.id)
        #expect(!HostEditorModel(editing: keyCopy, environment: environment).isCopyWithoutPassword)

        let passwordCopy = try #require(await actions.duplicateHost(passwordHost, label: "db copy"))
        #expect(passwordCopy.username == "admin")
        #expect(passwordCopy.authMethod == .password)
        #expect(!passwordCopy.hasPassword)
        #expect(try await environment.hosts.password(for: passwordCopy.id) == nil)
        let editor = HostEditorModel(editing: passwordCopy, environment: environment)
        #expect(editor.isCopyWithoutPassword)
        editor.newPassword = "typed"
        let saved = try #require(await editor.save())
        #expect(!HostEditorModel(editing: saved, environment: environment).isCopyWithoutPassword)
        #expect(!HostEditorModel(editing: passwordHost, environment: environment).isCopyWithoutPassword)
    }

    @Test func deleteRemovesAPinnedHost() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "old")
        let actions = LibraryActions(environment: environment)
        await actions.setPinned(true, host: host.id)
        #expect(await actions.deleteHost(host.id))
        #expect(environment.library.hosts.isEmpty)
        #expect(environment.library.pinnedHosts.isEmpty)
    }

    @Test func deleteThroughWindowConfirmation() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "old")
        let window = WindowModel(environment: environment)
        window.editHost(host.id)
        window.pendingDeletion = .host(host)
        await window.confirmDeletion()?.value
        #expect(window.pendingDeletion == nil)
        #expect(window.sheet == nil)
        #expect(environment.library.hosts.isEmpty)
    }

    @Test func movesBetweenFoldersAndReorders() async throws {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "Staging")
        let a = try await addHost(environment, label: "a")
        let b = try await addHost(environment, label: "b")
        let c = try await addHost(environment, label: "c")
        let actions = LibraryActions(environment: environment)

        await actions.moveHost(b.id, toFolder: folder.id)
        #expect(environment.library.host(b.id)?.folderID == folder.id)
        #expect(environment.library.hosts(in: folder.id).map(\.id) == [b.id])

        let all = environment.library.hosts.map(\.id)
        await actions.moveHost(c.id, before: a.id, visible: all)
        #expect(environment.library.hosts.map(\.id) == [c.id, a.id, b.id])

        await actions.stepHost(c.id, by: 1, visible: environment.library.hosts.map(\.id))
        #expect(environment.library.hosts.map(\.id) == [a.id, c.id, b.id])
        #expect(actions.failure == nil)
    }

    @Test func pinsAndOrdersPinnedHosts() async throws {
        let environment = try await makeEnvironment()
        let a = try await addHost(environment, label: "a")
        let b = try await addHost(environment, label: "b")
        let actions = LibraryActions(environment: environment)
        await actions.setPinned(true, host: a.id)
        await actions.setPinned(true, host: b.id)
        let home = HomeViewModel(environment: environment)
        #expect(home.pinnedHosts.map(\.id) == [a.id, b.id])
        await actions.movePinned(b.id, before: a.id)
        #expect(home.pinnedHosts.map(\.id) == [b.id, a.id])
        await actions.setPinned(false, host: b.id)
        #expect(home.pinnedHosts.map(\.id) == [a.id])
        #expect(actions.failure == nil)
    }

    @Test func searchAndSortInHostsScreen() async throws {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "Homelab")
        let nas = try await addHost(environment, label: "nas", hostname: "192.168.1.40", folder: folder.id)
        let alpha = try await addHost(environment, label: "alpha", hostname: "10.0.0.9", folder: folder.id)
        _ = try await addHost(environment, label: "elsewhere")
        let model = HostsViewModel(folder: folder.id, environment: environment)
        #expect(model.members.count == 2)
        #expect(model.visibleHosts.map(\.id) == [nas.id, alpha.id])
        #expect(model.canReorder)
        model.sortOrder = .name
        #expect(model.visibleHosts.map(\.id) == [alpha.id, nas.id])
        #expect(!model.canReorder)
        model.sortOrder = .address
        #expect(model.visibleHosts.map(\.id) == [alpha.id, nas.id])
        model.sortOrder = .manual
        model.searchText = "192.168"
        #expect(model.visibleHosts.map(\.id) == [nas.id])
        #expect(!model.canReorder)
    }

    @Test func firstLaunchAndRecentHosts() async throws {
        let environment = try await makeEnvironment()
        let home = HomeViewModel(environment: environment)
        #expect(home.isFirstLaunch)
        let host = try await addHost(environment, label: "a")
        #expect(!home.isFirstLaunch)
        #expect(!home.hasConnectionHistory)
        #expect(home.recentHosts.map(\.id) == [host.id])
    }
}

@MainActor
@Suite("Folders", .removesDefaultsSuites)
struct FolderTests {
    @Test func createsAndEditsAFolder() async throws {
        let environment = try await makeEnvironment()
        let editor = FolderEditorModel(newOf: .hosts, environment: environment)
        editor.name = ""
        #expect(await editor.save() == nil)
        #expect(editor.error == .emptyLabel)
        editor.name = "Clients"
        #expect(editor.error == nil)
        editor.symbol = "briefcase"
        editor.color = .amber
        let folder = try #require(await editor.save())
        #expect(folder.symbol == "briefcase")
        #expect(folder.color == .amber)

        let edit = FolderEditorModel(editing: folder, environment: environment)
        #expect(edit.color == .amber)
        edit.name = "Customers"
        edit.symbol = "\u{1F469}\u{200D}\u{1F4BB}"
        let renamed = try #require(await edit.save())
        #expect(renamed.name == "Customers")
        #expect(environment.library.folder(folder.id)?.symbol == edit.symbol)
        #expect(environment.library.hostFolders.map(\.name) == ["Customers"])
    }

    @Test func deletingAFolderKeepsItsHosts() async throws {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "Old")
        let host = try await addHost(environment, label: "keeper", folder: folder.id)
        let window = WindowModel(environment: environment)
        window.selection = .folder(folder.id)
        #expect(FolderEditorModel(editing: folder, environment: environment).memberCount == 1)
        window.pendingDeletion = .folder(folder)
        await window.confirmDeletion()?.value
        #expect(environment.library.hostFolders.isEmpty)
        #expect(environment.library.host(host.id)?.folderID == nil)
        #expect(window.selection == .allHosts)
    }

    @Test func reordersFolders() async throws {
        let environment = try await makeEnvironment()
        let a = try await addFolder(environment, name: "A")
        let b = try await addFolder(environment, name: "B")
        let c = try await addFolder(environment, name: "C")
        let actions = LibraryActions(environment: environment)
        await actions.moveFolder(c.id, before: a.id, kind: .hosts)
        #expect(environment.library.hostFolders.map(\.id) == [c.id, a.id, b.id])
        await actions.stepFolder(c.id, by: 1, kind: .hosts)
        #expect(environment.library.hostFolders.map(\.id) == [a.id, c.id, b.id])
    }

    @Test func newHostGoesIntoTheSelectedFolder() async throws {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "F")
        let window = WindowModel(environment: environment)
        window.selection = .folder(folder.id)
        window.newHost()
        guard case .host(let editor) = window.sheet else {
            Issue.record("No host sheet")
            return
        }
        #expect(editor.folderID == folder.id)
    }
}
