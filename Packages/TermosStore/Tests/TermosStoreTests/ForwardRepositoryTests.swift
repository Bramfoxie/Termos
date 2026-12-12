import Foundation
import Testing

@testable import TermosStore

@MainActor
private func makeHost(_ fixture: StoreFixture) throws -> HostSnapshot {
    try fixture.hosts.create(NewHost(label: "web", hostname: "example.com"))
}

@Test @MainActor func forwardCRUD() throws {
    let fixture = try StoreFixture()
    let host = try makeHost(fixture)
    let folder = try fixture.folders.create(NewFolder(name: "tunnels", kind: .forwards))
    let rules = [ForwardRule(listenPort: 5432, destinationHost: "db", destinationPort: 5432)]
    let created = try fixture.forwards.create(NewForward(
        name: "db", hostID: host.id, folderID: folder.id,
        kind: .local, rules: rules, enabled: true,
        autoStart: .always, tint: 2))
    #expect(created.name == "db")
    #expect(created.hostID == host.id)
    #expect(created.hostLabel == "web")
    #expect(created.rules == rules)
    #expect(created.enabled)
    #expect(created.autoStart == .always)
    #expect(try fixture.forwards.list(folderID: nil).count == 1)
    #expect(try fixture.forwards.list(folderID: folder.id).count == 1)
    let updated = try fixture.forwards.update(created.id, ForwardEdit(
        name: "db 2", hostID: host.id, kind: .remote,
        rules: [ForwardRule(bindAddress: "0.0.0.0", listenPort: 9090,
                            destinationHost: "app", destinationPort: 80)]))
    #expect(updated.name == "db 2")
    #expect(updated.kind == .remote)
    #expect(updated.rules.count == 1)
    #expect(!updated.enabled)
    #expect(try fixture.forwards.setEnabled(true, for: created.id).enabled)
    #expect(try fixture.forwards.markConnected(created.id).lastConnectedAt != nil)
    try fixture.forwards.delete(created.id)
    #expect(try fixture.forwards.list(folderID: nil).isEmpty)
}

@Test @MainActor func forwardRequiresHostAndValidInput() throws {
    let fixture = try StoreFixture()
    let rules = [ForwardRule(listenPort: 8080, destinationHost: "db", destinationPort: 80)]
    #expect(throws: StoreError.unknownHost) {
        try fixture.forwards.create(NewForward(
            name: "x", hostID: UUID(), kind: .local, rules: rules))
    }
    let host = try makeHost(fixture)
    #expect(throws: StoreError.emptyLabel) {
        try fixture.forwards.create(NewForward(name: " ", hostID: host.id, kind: .local, rules: rules))
    }
    #expect(throws: StoreError.incompleteRule) {
        try fixture.forwards.create(NewForward(name: "x", hostID: host.id, kind: .local, rules: []))
    }
    let duplicated = [
        ForwardRule(listenPort: 8080, destinationHost: "a", destinationPort: 80),
        ForwardRule(listenPort: 8080, destinationHost: "b", destinationPort: 80),
    ]
    #expect(throws: StoreError.duplicateListenPort) {
        try fixture.forwards.create(NewForward(name: "x", hostID: host.id, kind: .local, rules: duplicated))
    }
    let hostsFolder = try fixture.folders.create(NewFolder(name: "servers", kind: .hosts))
    #expect(throws: StoreError.folderKindMismatch) {
        try fixture.forwards.create(NewForward(
            name: "x", hostID: host.id, folderID: hostsFolder.id, kind: .local, rules: rules))
    }
    #expect(throws: StoreError.recordNotFound) { try fixture.forwards.get(UUID()) }
}

@Test @MainActor func forwardReorder() throws {
    let fixture = try StoreFixture()
    let host = try makeHost(fixture)
    let rules = [ForwardRule(listenPort: 8080, destinationHost: "db", destinationPort: 80)]
    let first = try fixture.forwards.create(NewForward(name: "a", hostID: host.id, kind: .local, rules: rules))
    let second = try fixture.forwards.create(NewForward(name: "b", hostID: host.id, kind: .local, rules: rules))
    let reordered = try fixture.forwards.reorder([second.id, first.id])
    #expect(reordered.map(\.id) == [second.id, first.id])
    #expect(throws: StoreError.reorderMismatch) { try fixture.forwards.reorder([first.id]) }
}

@Test @MainActor func rulesPayloadRoundTrips() throws {
    let rules = [
        ForwardRule(bindAddress: "::1", listenPort: 8080, destinationHost: "db", destinationPort: 5432),
        ForwardRule(listenPort: 9090, destinationHost: "app", destinationPort: 80),
    ]
    let data = try #require(Forward.encodeRules(rules))
    #expect(Forward.decodeRules(data) == rules)
    #expect(Forward.decodeRules(Data()) == [])
    #expect(Forward.decodeRules(Data("garbage".utf8)) == nil)
}
