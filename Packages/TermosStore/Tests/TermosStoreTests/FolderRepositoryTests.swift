import Foundation
import Testing

@testable import TermosStore

@Test func folderCRUD() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.folders.create(NewFolder(name: "Work", symbol: "server.rack", kind: .hosts))
    #expect(created.name == "Work")
    #expect(created.symbol == "server.rack")
    #expect(created.kind == .hosts)
    #expect(try await fixture.folders.list(kind: nil).count == 1)
    #expect(try await fixture.folders.list(kind: .forwards).isEmpty)
    let fetched = try await fixture.folders.get(created.id)
    #expect(fetched == created)
    #expect(created.color == nil)
    let updated = try await fixture.folders.update(created.id, FolderEdit(name: "Home", symbol: "house", color: .indigo))
    #expect(updated.name == "Home")
    #expect(updated.color == .indigo)
    #expect(try await fixture.folders.get(created.id).color == .indigo)
    #expect(try await fixture.folders.update(created.id, FolderEdit(name: "Home")).color == nil)
    try await fixture.folders.delete(created.id)
    #expect(try await fixture.folders.list(kind: nil).isEmpty)
}

@Test func folderKeepsItsColorFromCreation() async throws {
    let fixture = try StoreFixture()
    let created = try await fixture.folders.create(NewFolder(name: "Work", color: .slate, kind: .forwards))
    #expect(created.color == .slate)
}

@Test func folderRejectsEmptyName() async throws {
    let fixture = try StoreFixture()
    await #expect(throws: StoreError.emptyLabel) {
        try await fixture.folders.create(NewFolder(name: "  ", kind: .hosts))
    }
}

@Test func folderReorder() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.folders.create(NewFolder(name: "a", kind: .hosts))
    let second = try await fixture.folders.create(NewFolder(name: "b", kind: .hosts))
    let third = try await fixture.folders.create(NewFolder(name: "c", kind: .hosts))
    #expect(try await fixture.folders.list(kind: nil).map(\.id) == [first.id, second.id, third.id])
    let reordered = try await fixture.folders.reorder([third.id, first.id, second.id])
    #expect(reordered.map(\.id) == [third.id, first.id, second.id])
    await #expect(throws: StoreError.reorderMismatch) {
        try await fixture.folders.reorder([first.id, second.id])
    }
    await #expect(throws: StoreError.recordNotFound) { try await fixture.folders.get(UUID()) }
}

@Test func deletingFolderUngroupsHostsAndForwards() async throws {
    let fixture = try StoreFixture()
    let folder = try await fixture.folders.create(NewFolder(name: "grouped", kind: .hosts))
    let forwardFolder = try await fixture.folders.create(NewFolder(name: "tunnels", kind: .forwards))
    let host = try await fixture.hosts.create(NewHost(label: "web", hostname: "example.com", folderID: folder.id))
    #expect(host.folderID == folder.id)
    let forward = try await fixture.forwards.create(NewForward(
        name: "db",
        hostID: host.id,
        folderID: forwardFolder.id,
        kind: .local,
        rules: [ForwardRule(listenPort: 5432, destinationHost: "db", destinationPort: 5432)]
    ))
    try await fixture.folders.delete(folder.id)
    #expect(try await fixture.hosts.get(host.id).folderID == nil)
    #expect(try await fixture.hosts.list(folderID: nil).count == 1)
    try await fixture.folders.delete(forwardFolder.id)
    #expect(try await fixture.forwards.get(forward.id).folderID == nil)
}

@Test func hostRejectsForwardFolder() async throws {
    let fixture = try StoreFixture()
    let folder = try await fixture.folders.create(NewFolder(name: "tunnels", kind: .forwards))
    await #expect(throws: StoreError.folderKindMismatch) {
        try await fixture.hosts.create(NewHost(label: "web", hostname: "example.com", folderID: folder.id))
    }
    await #expect(throws: StoreError.unknownFolder) {
        try await fixture.hosts.create(NewHost(label: "web", hostname: "example.com", folderID: UUID()))
    }
}
