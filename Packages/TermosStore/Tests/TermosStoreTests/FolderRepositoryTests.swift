import Foundation
import Testing

@testable import TermosStore

@Test @MainActor func folderCRUD() throws {
    let fixture = try StoreFixture()
    let created = try fixture.folders.create(NewFolder(name: "Work", symbol: "server.rack", kind: .hosts))
    #expect(created.name == "Work")
    #expect(created.symbol == "server.rack")
    #expect(created.kind == .hosts)
    #expect(try fixture.folders.list(kind: nil).count == 1)
    #expect(try fixture.folders.list(kind: .forwards).isEmpty)
    let fetched = try fixture.folders.get(created.id)
    #expect(fetched == created)
    let updated = try fixture.folders.update(created.id, FolderEdit(name: "Home", symbol: "house"))
    #expect(updated.name == "Home")
    try fixture.folders.delete(created.id)
    #expect(try fixture.folders.list(kind: nil).isEmpty)
}

@Test @MainActor func folderRejectsEmptyName() throws {
    let fixture = try StoreFixture()
    #expect(throws: StoreError.emptyLabel) {
        try fixture.folders.create(NewFolder(name: "  ", kind: .hosts))
    }
}

@Test @MainActor func folderReorder() throws {
    let fixture = try StoreFixture()
    let first = try fixture.folders.create(NewFolder(name: "a", kind: .hosts))
    let second = try fixture.folders.create(NewFolder(name: "b", kind: .hosts))
    let third = try fixture.folders.create(NewFolder(name: "c", kind: .hosts))
    #expect(try fixture.folders.list(kind: nil).map(\.id) == [first.id, second.id, third.id])
    let reordered = try fixture.folders.reorder([third.id, first.id, second.id])
    #expect(reordered.map(\.id) == [third.id, first.id, second.id])
    #expect(throws: StoreError.reorderMismatch) {
        try fixture.folders.reorder([first.id, second.id])
    }
    #expect(throws: StoreError.recordNotFound) { try fixture.folders.get(UUID()) }
}

@Test @MainActor func deletingFolderUngroupsHostsAndForwards() throws {
    let fixture = try StoreFixture()
    let folder = try fixture.folders.create(NewFolder(name: "grouped", kind: .hosts))
    let forwardFolder = try fixture.folders.create(NewFolder(name: "tunnels", kind: .forwards))
    let host = try fixture.hosts.create(NewHost(label: "web", hostname: "example.com", folderID: folder.id))
    #expect(host.folderID == folder.id)
    let forward = try fixture.forwards.create(NewForward(
        name: "db",
        hostID: host.id,
        folderID: forwardFolder.id,
        kind: .local,
        rules: [ForwardRule(listenPort: 5432, destinationHost: "db", destinationPort: 5432)]
    ))
    try fixture.folders.delete(folder.id)
    #expect(try fixture.hosts.get(host.id).folderID == nil)
    #expect(try fixture.hosts.list(folderID: nil).count == 1)
    try fixture.folders.delete(forwardFolder.id)
    #expect(try fixture.forwards.get(forward.id).folderID == nil)
}

@Test @MainActor func hostRejectsForwardFolder() throws {
    let fixture = try StoreFixture()
    let folder = try fixture.folders.create(NewFolder(name: "tunnels", kind: .forwards))
    #expect(throws: StoreError.folderKindMismatch) {
        try fixture.hosts.create(NewHost(label: "web", hostname: "example.com", folderID: folder.id))
    }
    #expect(throws: StoreError.unknownFolder) {
        try fixture.hosts.create(NewHost(label: "web", hostname: "example.com", folderID: UUID()))
    }
}
