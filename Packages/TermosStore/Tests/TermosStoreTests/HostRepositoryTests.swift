import Foundation
import Testing

@testable import TermosStore

private func localRule(_ port: Int = 8080) -> ForwardRule {
    ForwardRule(listenPort: port, destinationHost: "db.internal", destinationPort: 5432)
}

@Test func hostCRUD() async throws {
    let fixture = try StoreFixture()
    let folder = try await fixture.folders.create(NewFolder(name: "prod", kind: .hosts))
    let created = try await fixture.hosts.create(NewHost(
        label: "web 1", hostname: "example.com", port: 2222,
        folderID: folder.id, username: "deploy", authMethod: .password, password: "pw",
        tint: .green, startupCommand: "uptime", aiVisible: true))
    #expect(created.label == "web 1")
    #expect(created.port == 2222)
    #expect(created.folderID == folder.id)
    #expect(created.folderName == "prod")
    #expect(created.username == "deploy")
    #expect(created.authMethod == .password)
    #expect(created.hasPassword)
    #expect(created.tint == .green)
    #expect(try await fixture.hosts.list(folderID: nil).count == 1)
    #expect(try await fixture.hosts.list(folderID: folder.id).count == 1)
    #expect(try await fixture.hosts.list(folderID: UUID()).isEmpty)
    let updated = try await fixture.hosts.update(created.id, HostEdit(
        label: "web 2", hostname: "example.org", port: 22, tint: nil))
    #expect(updated.label == "web 2")
    #expect(updated.folderID == nil)
    #expect(updated.authMethod == .ask)
    #expect(!updated.hasPassword)
    #expect(try fixture.secrets.listReferences().isEmpty)
    #expect(updated.tint == nil)
    #expect(try await fixture.hosts.markConnected(created.id).lastConnectedAt != nil)
    #expect(try await fixture.hosts.recordDetectedOS("Ubuntu 24.04", for: created.id).detectedOS == "Ubuntu 24.04")
    try await fixture.hosts.delete(created.id)
    #expect(try await fixture.hosts.list(folderID: nil).isEmpty)
}

@Test func hostRejectsBadInput() async throws {
    let fixture = try StoreFixture()
    await #expect(throws: StoreError.emptyLabel) {
        try await fixture.hosts.create(NewHost(label: "", hostname: "example.com"))
    }
    await #expect(throws: StoreError.invalidHostname) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "999.0.0.1"))
    }
    await #expect(throws: StoreError.invalidPort) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", port: 0))
    }
    await #expect(throws: StoreError.unknownKey) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", authMethod: .key, keyID: UUID()))
    }
    await #expect(throws: StoreError.unknownKey) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", authMethod: .key))
    }
    await #expect(throws: StoreError.secretNotAllowed) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", authMethod: .agent, password: "pw"))
    }
    await #expect(throws: StoreError.secretRequired) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", authMethod: .password, password: ""))
    }
    await #expect(throws: StoreError.unknownHost) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", jumpHostID: UUID()))
    }
    await #expect(throws: StoreError.invalidSymbol) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", symbol: "bad symbol"))
    }
    await #expect(throws: StoreError.invalidPalette) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", paletteID: ""))
    }
    await #expect(throws: StoreError.recordNotFound) { try await fixture.hosts.get(UUID()) }
}

@Test func hostUpdateRejectsTheSameBadInputAsCreate() async throws {
    let fixture = try StoreFixture()
    let host = try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com"))
    func edit(_ change: (inout HostEdit) -> Void) -> HostEdit {
        var value = HostEdit(label: "x", hostname: "example.com")
        change(&value)
        return value
    }
    await #expect(throws: StoreError.emptyLabel) {
        try await fixture.hosts.update(host.id, edit { $0.label = "" })
    }
    await #expect(throws: StoreError.invalidHostname) {
        try await fixture.hosts.update(host.id, edit { $0.hostname = "999.0.0.1" })
    }
    await #expect(throws: StoreError.invalidPort) {
        try await fixture.hosts.update(host.id, edit { $0.port = 0 })
    }
    await #expect(throws: StoreError.invalidUsername) {
        try await fixture.hosts.update(host.id, edit { $0.username = "a\u{7}b" })
    }
    await #expect(throws: StoreError.unknownKey) {
        try await fixture.hosts.update(host.id, edit { $0.authMethod = .key; $0.keyID = UUID() })
    }
    await #expect(throws: StoreError.secretNotAllowed) {
        try await fixture.hosts.update(host.id, edit { $0.password = .set("pw") })
    }
    await #expect(throws: StoreError.unknownHost) {
        try await fixture.hosts.update(host.id, edit { $0.jumpHostID = UUID() })
    }
    await #expect(throws: StoreError.invalidSymbol) {
        try await fixture.hosts.update(host.id, edit { $0.symbol = "bad symbol" })
    }
    await #expect(throws: StoreError.invalidPalette) {
        try await fixture.hosts.update(host.id, edit { $0.paletteID = "" })
    }
    await #expect(throws: StoreError.invalidFontSize) {
        try await fixture.hosts.update(host.id, edit { $0.fontSize = -1 })
    }
    await #expect(throws: StoreError.invalidFontSize) {
        try await fixture.hosts.update(host.id, edit { $0.fontFamily = " " })
    }
    #expect(try await fixture.hosts.get(host.id) == host)
}

@Test func hostRejectsJumpCycles() async throws {
    let fixture = try StoreFixture()
    let jumpID = UUID()
    await #expect(throws: StoreError.jumpHostCycle) {
        try await fixture.hosts.create(NewHost(
            id: jumpID, label: "self", hostname: "a.example.com", jumpHostID: jumpID))
    }
    let first = try await fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try await fixture.hosts.create(NewHost(
        label: "b", hostname: "b.example.com", jumpHostID: first.id))
    await #expect(throws: StoreError.jumpHostCycle) {
        try await fixture.hosts.update(first.id, HostEdit(
            label: "a", hostname: "a.example.com", jumpHostID: second.id))
    }
    let via = try await fixture.hosts.update(first.id, HostEdit(
        label: "a", hostname: "a.example.com", jumpHostID: nil))
    #expect(via.jumpHostID == nil)
    let direct = try await fixture.hosts.update(second.id, HostEdit(
        label: "b", hostname: "b.example.com", jumpHostID: first.id))
    #expect(direct.jumpHostID == first.id)
    #expect(direct.jumpHostLabel == "a")
}

@Test func deletingHostCascadesForwards() async throws {
    let fixture = try StoreFixture()
    let host = try await fixture.hosts.create(NewHost(label: "web", hostname: "example.com"))
    _ = try await fixture.forwards.create(NewForward(
        name: "a", hostID: host.id, kind: .local, rules: [localRule()]))
    _ = try await fixture.forwards.create(NewForward(
        name: "b", hostID: host.id, kind: .dynamic, rules: [ForwardRule(listenPort: 1080)]))
    #expect(try await fixture.forwards.list(folderID: nil).count == 2)
    try await fixture.hosts.delete(host.id)
    #expect(try await fixture.forwards.list(folderID: nil).isEmpty)
}

@Test func deletingHostNullifiesJumpReferences() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try await fixture.hosts.create(NewHost(
        label: "b", hostname: "b.example.com", jumpHostID: first.id))
    try await fixture.hosts.delete(first.id)
    #expect(try await fixture.hosts.get(second.id).jumpHostID == nil)
}

@Test func hostPasswordIsOwnedByTheHost() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.hosts.create(NewHost(
        label: "a", hostname: "a.example.com", username: "root", authMethod: .password, password: "one"))
    let second = try await fixture.hosts.create(NewHost(
        label: "b", hostname: "b.example.com", username: "root", authMethod: .password, password: "two"))
    #expect(try await fixture.hosts.password(for: first.id) == "one")
    #expect(try await fixture.hosts.connectionSecrets(for: second.id).password == "two")
    #expect(try await fixture.hosts.connectionSecrets(for: second.id).username == "root")

    var edit = HostEdit(first)
    edit.password = .set("three")
    _ = try await fixture.hosts.update(first.id, edit)
    #expect(try await fixture.hosts.password(for: first.id) == "three")
    #expect(try fixture.secrets.listReferences().count == 2)

    edit = HostEdit(try await fixture.hosts.get(first.id))
    edit.label = "renamed"
    _ = try await fixture.hosts.update(first.id, edit)
    #expect(try await fixture.hosts.password(for: first.id) == "three")

    edit.password = .remove
    let removed = try await fixture.hosts.update(first.id, edit)
    #expect(removed.authMethod == .password)
    #expect(!removed.hasPassword)
    #expect(try await fixture.hosts.connectionSecrets(for: first.id).password == nil)

    try await fixture.hosts.delete(second.id)
    #expect(try fixture.secrets.listReferences().isEmpty)
}

@Test func changingTheMethodDropsThePassword() async throws {
    let fixture = try StoreFixture()
    let key = try await fixture.keys.create(NewKey(name: "laptop", privateKey: testKey(), passphrase: "phrase"))
    let host = try await fixture.hosts.create(NewHost(
        label: "a", hostname: "a.example.com", username: "root", authMethod: .password, password: "pw"))
    var edit = HostEdit(host)
    edit.authMethod = .key
    edit.keyID = key.id
    let keyed = try await fixture.hosts.update(host.id, edit)
    #expect(keyed.keyID == key.id)
    #expect(keyed.keyName == "laptop")
    #expect(!keyed.hasPassword)
    let secrets = try await fixture.hosts.connectionSecrets(for: host.id)
    #expect(secrets.password == nil)
    #expect(secrets.privateKey == testKey().text)
    #expect(secrets.passphrase == "phrase")
    #expect(try fixture.secrets.listReferences().count == 2)

    edit = HostEdit(keyed)
    edit.authMethod = .agent
    edit.keyID = key.id
    let agent = try await fixture.hosts.update(host.id, edit)
    #expect(agent.keyID == nil)
    #expect(try await fixture.hosts.connectionSecrets(for: host.id).privateKey == nil)
}

@Test func detachingMovesThePasswordToTheSavedPasswords() async throws {
    let fixture = try StoreFixture()
    let host = try await fixture.hosts.create(NewHost(
        label: "db", hostname: "db.example.com", username: "admin", authMethod: .password, password: "pw"))
    var edit = HostEdit(host)
    edit.hostname = "other.example.com"
    edit.username = "root"
    edit.authMethod = .ask
    edit.password = .detach
    let moved = try await fixture.hosts.update(host.id, edit)
    #expect(moved.authMethod == .ask)
    #expect(!moved.hasPassword)
    let saved = try await fixture.savedPasswords.list()
    #expect(saved.map(\.name) == ["db"])
    #expect(saved.map(\.username) == ["admin"])
    #expect(try await fixture.savedPasswords.password(for: try #require(saved.first).id) == "pw")
    #expect(try fixture.secrets.listReferences().count == 1)
}

@Test func hostReorder() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try await fixture.hosts.create(NewHost(label: "b", hostname: "b.example.com"))
    let reordered = try await fixture.hosts.reorder([second.id, first.id])
    #expect(reordered.map(\.id) == [second.id, first.id])
    await #expect(throws: StoreError.reorderMismatch) { try await fixture.hosts.reorder([first.id]) }
}

@Test func hostKeepsAppearanceAndAISettings() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.hosts.create(NewHost(
        label: "web", hostname: "example.com",
        symbol: "os:ubuntu", tint: .slate, paletteID: "night", fontFamily: "Menlo", fontSize: 14,
        aiVisible: true, aiConfirmation: .neverConfirm, aiTab: .off))
    #expect(created.symbol == "os:ubuntu")
    #expect(created.tint == .slate)
    #expect(created.paletteID == "night")
    #expect(created.fontFamily == "Menlo")
    #expect(created.fontSize == 14)
    #expect(created.aiVisible)
    #expect(created.aiConfirmation == .neverConfirm)
    #expect(created.aiTab == .off)
    #expect(!created.isPinned)
    let fetched = try await fixture.hosts.get(created.id)
    #expect(fetched == created)
    var edit = HostEdit(
        label: "web", hostname: "example.com", symbol: nil, tint: .pink, paletteID: nil,
        aiConfirmation: .alwaysConfirm, aiTab: .on)
    edit.fontFamily = nil
    let updated = try await fixture.hosts.update(created.id, edit)
    #expect(updated.symbol == nil)
    #expect(updated.tint == .pink)
    #expect(updated.paletteID == nil)
    #expect(updated.fontFamily == nil)
    #expect(!updated.aiVisible)
    #expect(updated.aiConfirmation == .alwaysConfirm)
    #expect(updated.aiTab == .on)
}

@Test func everyTintRoundTripsThroughHosts() async throws {
    let fixture = try StoreFixture()
    for tint in TintName.allCases {
        let host = try await fixture.hosts.create(NewHost(label: tint.rawValue, hostname: "example.com", tint: tint))
        #expect(try await fixture.hosts.get(host.id).tint == tint)
    }
}

@Test func hostPinsKeepTheirOrder() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try await fixture.hosts.create(NewHost(label: "b", hostname: "b.example.com"))
    let third = try await fixture.hosts.create(NewHost(label: "c", hostname: "c.example.com"))
    _ = try await fixture.hosts.setPinned(true, for: third.id)
    _ = try await fixture.hosts.setPinned(true, for: first.id)
    let pinned = { () async throws -> [UUID] in
        try await fixture.hosts.list(folderID: nil).filter(\.isPinned).sorted { $0.pinOrder < $1.pinOrder }.map(\.id)
    }
    #expect(try await pinned() == [third.id, first.id])
    #expect(try await fixture.hosts.setPinned(true, for: third.id).pinOrder == 0)
    _ = try await fixture.hosts.reorderPinned([first.id, third.id])
    #expect(try await pinned() == [first.id, third.id])
    await #expect(throws: StoreError.reorderMismatch) {
        try await fixture.hosts.reorderPinned([first.id])
    }
    await #expect(throws: StoreError.reorderMismatch) {
        try await fixture.hosts.reorderPinned([first.id, third.id, second.id])
    }
    _ = try await fixture.hosts.setPinned(false, for: first.id)
    #expect(try await pinned() == [third.id])
    let unpinned = try await fixture.hosts.get(first.id)
    #expect(!unpinned.isPinned)
    _ = try await fixture.hosts.setPinned(true, for: first.id)
    #expect(try await pinned() == [third.id, first.id])
    await #expect(throws: StoreError.recordNotFound) {
        try await fixture.hosts.setPinned(true, for: UUID())
    }
}

@Test func lastConnectedAtTakesAnyDate() async throws {
    let fixture = try StoreFixture()
    let host = try await fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let past = Date(timeIntervalSince1970: 86_400)
    #expect(try await fixture.hosts.setLastConnectedAt(past, for: host.id).lastConnectedAt == past)
    #expect(try await fixture.hosts.get(host.id).lastConnectedAt == past)
    let earlier = Date(timeIntervalSince1970: 10)
    #expect(try await fixture.hosts.setLastConnectedAt(earlier, for: host.id).lastConnectedAt == earlier)
    await #expect(throws: StoreError.recordNotFound) {
        try await fixture.hosts.setLastConnectedAt(past, for: UUID())
    }
}

@Test func hostDraftMergeTakesEveryField() {
    let original = HostEdit(label: "a", hostname: "a.example.com")
    let draft = HostEdit(
        label: "b", hostname: "b.example.com", port: 2222, folderID: UUID(), sectionID: UUID(),
        username: "root", authMethod: .key, keyID: UUID(), password: .set("pw"), jumpHostID: UUID(), symbol: "os:debian", tint: .pink, paletteID: "night",
        fontFamily: "Menlo", fontSize: 17, startupCommand: "uptime", aiVisible: true,
        aiConfirmation: .neverConfirm, aiTab: .off)
    for (before, after) in zip(Mirror(reflecting: original).children, Mirror(reflecting: draft).children) {
        #expect(
            String(describing: before.value) != String(describing: after.value),
            "\(before.label ?? "") is not changed by the draft")
    }

    var changed = original
    changed.apply(draft, changedSince: original)
    #expect(changed == draft)

    var kept = draft
    kept.apply(original, changedSince: original)
    #expect(kept == draft)
}
