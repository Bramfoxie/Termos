import Foundation
import SwiftData
import Testing

@testable import TermosStore

private func makeHost(_ fixture: StoreFixture) async throws -> HostSnapshot {
    try await fixture.hosts.create(NewHost(label: "web", hostname: "example.com"))
}

@Test func forwardCRUD() async throws {
    let fixture = try StoreFixture()
    let host = try await makeHost(fixture)
    let folder = try await fixture.folders.create(NewFolder(name: "tunnels", kind: .forwards))
    let rules = [ForwardRule(listenPort: 5432, destinationHost: "db", destinationPort: 5432)]
    let created = try await fixture.forwards.create(NewForward(
        name: "db", hostID: host.id, folderID: folder.id,
        kind: .local, rules: rules, enabled: true,
        autoStart: .always, tint: .amber))
    #expect(created.name == "db")
    #expect(created.hostID == host.id)
    #expect(created.hostLabel == "web")
    #expect(created.rules == rules)
    #expect(created.enabled)
    #expect(created.autoStart == .always)
    #expect(created.tint == .amber)
    #expect(try await fixture.forwards.list(folderID: nil).count == 1)
    #expect(try await fixture.forwards.list(folderID: folder.id).count == 1)
    let updated = try await fixture.forwards.update(created.id, ForwardEdit(
        name: "db 2", hostID: host.id, kind: .remote,
        rules: [ForwardRule(bindAddress: "0.0.0.0", listenPort: 9090,
                            destinationHost: "app", destinationPort: 80)]))
    #expect(updated.name == "db 2")
    #expect(updated.kind == .remote)
    #expect(updated.rules.count == 1)
    #expect(!updated.enabled)
    #expect(try await fixture.forwards.setEnabled(true, for: created.id).enabled)
    #expect(try await fixture.forwards.markConnected(created.id).lastConnectedAt != nil)
    try await fixture.forwards.delete(created.id)
    #expect(try await fixture.forwards.list(folderID: nil).isEmpty)
}

@Test func forwardRequiresHostAndValidInput() async throws {
    let fixture = try StoreFixture()
    let rules = [ForwardRule(listenPort: 8080, destinationHost: "db", destinationPort: 80)]
    await #expect(throws: StoreError.unknownHost) {
        try await fixture.forwards.create(NewForward(
            name: "x", hostID: UUID(), kind: .local, rules: rules))
    }
    let host = try await makeHost(fixture)
    await #expect(throws: StoreError.emptyLabel) {
        try await fixture.forwards.create(NewForward(name: " ", hostID: host.id, kind: .local, rules: rules))
    }
    await #expect(throws: StoreError.incompleteRule) {
        try await fixture.forwards.create(NewForward(name: "x", hostID: host.id, kind: .local, rules: []))
    }
    let duplicated = [
        ForwardRule(listenPort: 8080, destinationHost: "a", destinationPort: 80),
        ForwardRule(listenPort: 8080, destinationHost: "b", destinationPort: 80),
    ]
    await #expect(throws: StoreError.duplicateListenPort) {
        try await fixture.forwards.create(NewForward(name: "x", hostID: host.id, kind: .local, rules: duplicated))
    }
    let hostsFolder = try await fixture.folders.create(NewFolder(name: "servers", kind: .hosts))
    await #expect(throws: StoreError.folderKindMismatch) {
        try await fixture.forwards.create(NewForward(
            name: "x", hostID: host.id, folderID: hostsFolder.id, kind: .local, rules: rules))
    }
    await #expect(throws: StoreError.recordNotFound) { try await fixture.forwards.get(UUID()) }
}

@Test func forwardUpdateRejectsTheSameBadInputAsCreate() async throws {
    let fixture = try StoreFixture()
    let host = try await makeHost(fixture)
    let rules = [ForwardRule(listenPort: 8080, destinationHost: "db", destinationPort: 80)]
    let created = try await fixture.forwards.create(NewForward(
        name: "x", hostID: host.id, kind: .local, rules: rules))
    func edit(_ change: (inout ForwardEdit) -> Void) -> ForwardEdit {
        var value = ForwardEdit(name: "x", hostID: host.id, kind: .local, rules: rules)
        change(&value)
        return value
    }
    await #expect(throws: StoreError.emptyLabel) {
        try await fixture.forwards.update(created.id, edit { $0.name = " " })
    }
    await #expect(throws: StoreError.incompleteRule) {
        try await fixture.forwards.update(created.id, edit { $0.rules = [] })
    }
    await #expect(throws: StoreError.duplicateListenPort) {
        try await fixture.forwards.update(created.id, edit {
            $0.rules = [
                ForwardRule(listenPort: 8080, destinationHost: "a", destinationPort: 80),
                ForwardRule(listenPort: 8080, destinationHost: "b", destinationPort: 80),
            ]
        })
    }
    await #expect(throws: StoreError.unknownHost) {
        try await fixture.forwards.update(created.id, edit { $0.hostID = UUID() })
    }
    let wrongKindFolder = try await fixture.folders.create(NewFolder(name: "other", kind: .hosts))
    await #expect(throws: StoreError.folderKindMismatch) {
        try await fixture.forwards.update(created.id, edit { $0.folderID = wrongKindFolder.id })
    }
    #expect(try await fixture.forwards.get(created.id) == created)
}

@Test func forwardReorder() async throws {
    let fixture = try StoreFixture()
    let host = try await makeHost(fixture)
    let rules = [ForwardRule(listenPort: 8080, destinationHost: "db", destinationPort: 80)]
    let first = try await fixture.forwards.create(NewForward(name: "a", hostID: host.id, kind: .local, rules: rules))
    let second = try await fixture.forwards.create(NewForward(name: "b", hostID: host.id, kind: .local, rules: rules))
    let reordered = try await fixture.forwards.reorder([second.id, first.id])
    #expect(reordered.map(\.id) == [second.id, first.id])
    await #expect(throws: StoreError.reorderMismatch) { try await fixture.forwards.reorder([first.id]) }
}

@Test func rulesPayloadRoundTrips() async throws {
    let rules = [
        ForwardRule(bindAddress: "::1", listenPort: 8080, destinationHost: "db", destinationPort: 5432),
        ForwardRule(listenPort: 9090, destinationHost: "app", destinationPort: 80),
    ]
    let data = try #require(Forward.encodeRules(rules))
    #expect(Forward.decodeRules(data) == rules)
    #expect(Forward.decodeRules(Data()) == [])
    #expect(Forward.decodeRules(Data("garbage".utf8)) == nil)
}

@Test func unsupportedRuleVersionsDoNotDecode() throws {
    let encoder = JSONEncoder()
    let zero = try encoder.encode(RulesPayload(version: 0, rules: []))
    #expect(Forward.decodeRules(zero) == nil)
    let future = try encoder.encode(RulesPayload(version: 99, rules: []))
    #expect(Forward.decodeRules(future) == nil)
}

@Test func corruptRulesDoNotBreakTheList() async throws {
    let fixture = try StoreFixture()
    let host = try await makeHost(fixture)
    let rules = [ForwardRule(listenPort: 5432, destinationHost: "db", destinationPort: 5432)]
    let intact = try await fixture.forwards.create(NewForward(
        name: "ok", hostID: host.id, kind: .local, rules: rules))
    let damaged = try await fixture.forwards.create(NewForward(
        name: "broken", hostID: host.id, kind: .local, rules: rules))
    let context = ModelContext(fixture.container)
    let rows = try context.fetch(FetchDescriptor<Forward>())
    let row = try #require(rows.first(where: { $0.id == damaged.id }))
    row.rulesData = Data("garbage".utf8)
    try context.save()
    let list = try await fixture.forwards.list(folderID: nil)
    #expect(list.count == 2)
    let broken = try #require(list.first(where: { $0.rulesCorrupt }))
    #expect(broken.id == damaged.id)
    #expect(broken.rules.isEmpty)
    let kept = try #require(list.first(where: { $0.id == intact.id }))
    #expect(!kept.rulesCorrupt)
    #expect(kept.rules == rules)
    #expect((try await fixture.forwards.get(damaged.id)).rulesCorrupt)
    #expect(try await fixture.forwards.setEnabled(true, for: damaged.id).enabled)
    #expect(try await fixture.forwards.markConnected(damaged.id).lastConnectedAt != nil)
    #expect((try await fixture.forwards.get(damaged.id)).rulesCorrupt)
}
