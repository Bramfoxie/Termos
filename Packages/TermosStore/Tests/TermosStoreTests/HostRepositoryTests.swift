import Foundation
import Testing

@testable import TermosStore

private func localRule(_ port: Int = 8080) -> ForwardRule {
    ForwardRule(listenPort: port, destinationHost: "db.internal", destinationPort: 5432)
}

@Test @MainActor func hostCRUD() throws {
    let fixture = try StoreFixture()
    let folder = try fixture.folders.create(NewFolder(name: "prod", kind: .hosts))
    let identity = try fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: SecretInput(value: "pw")))
    let created = try fixture.hosts.create(NewHost(
        label: "web 1", hostname: "example.com", port: 2222,
        folderID: folder.id, identityID: identity.id,
        tint: 3, startupCommand: "uptime", aiVisible: true))
    #expect(created.label == "web 1")
    #expect(created.port == 2222)
    #expect(created.folderID == folder.id)
    #expect(created.folderName == "prod")
    #expect(created.identityID == identity.id)
    #expect(created.tint == 3)
    #expect(try fixture.hosts.list(folderID: nil).count == 1)
    #expect(try fixture.hosts.list(folderID: folder.id).count == 1)
    #expect(try fixture.hosts.list(folderID: UUID()).isEmpty)
    let updated = try fixture.hosts.update(created.id, HostEdit(
        label: "web 2", hostname: "example.org", port: 22, tint: nil))
    #expect(updated.label == "web 2")
    #expect(updated.folderID == nil)
    #expect(updated.identityID == nil)
    #expect(updated.tint == nil)
    #expect(try fixture.hosts.markConnected(created.id).lastConnectedAt != nil)
    #expect(try fixture.hosts.recordDetectedOS("Ubuntu 24.04", for: created.id).detectedOS == "Ubuntu 24.04")
    try fixture.hosts.delete(created.id)
    #expect(try fixture.hosts.list(folderID: nil).isEmpty)
}

@Test @MainActor func hostRejectsBadInput() throws {
    let fixture = try StoreFixture()
    #expect(throws: StoreError.emptyLabel) {
        try fixture.hosts.create(NewHost(label: "", hostname: "example.com"))
    }
    #expect(throws: StoreError.invalidHostname) {
        try fixture.hosts.create(NewHost(label: "x", hostname: "999.0.0.1"))
    }
    #expect(throws: StoreError.invalidPort) {
        try fixture.hosts.create(NewHost(label: "x", hostname: "example.com", port: 0))
    }
    #expect(throws: StoreError.unknownIdentity) {
        try fixture.hosts.create(NewHost(label: "x", hostname: "example.com", identityID: UUID()))
    }
    #expect(throws: StoreError.unknownHost) {
        try fixture.hosts.create(NewHost(label: "x", hostname: "example.com", jumpHostID: UUID()))
    }
    #expect(throws: StoreError.invalidTint) {
        try fixture.hosts.create(NewHost(label: "x", hostname: "example.com", tint: 9))
    }
    #expect(throws: StoreError.recordNotFound) { try fixture.hosts.get(UUID()) }
}

@Test @MainActor func hostRejectsJumpCycles() throws {
    let fixture = try StoreFixture()
    let jumpID = UUID()
    #expect(throws: StoreError.jumpHostCycle) {
        try fixture.hosts.create(NewHost(
            id: jumpID, label: "self", hostname: "a.example.com", jumpHostID: jumpID))
    }
    let first = try fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try fixture.hosts.create(NewHost(
        label: "b", hostname: "b.example.com", jumpHostID: first.id))
    #expect(throws: StoreError.jumpHostCycle) {
        try fixture.hosts.update(first.id, HostEdit(
            label: "a", hostname: "a.example.com", jumpHostID: second.id))
    }
    let via = try fixture.hosts.update(first.id, HostEdit(
        label: "a", hostname: "a.example.com", jumpHostID: nil))
    #expect(via.jumpHostID == nil)
    let direct = try fixture.hosts.update(second.id, HostEdit(
        label: "b", hostname: "b.example.com", jumpHostID: first.id))
    #expect(direct.jumpHostID == first.id)
    #expect(direct.jumpHostLabel == "a")
}

@Test @MainActor func deletingHostCascadesForwards() throws {
    let fixture = try StoreFixture()
    let host = try fixture.hosts.create(NewHost(label: "web", hostname: "example.com"))
    _ = try fixture.forwards.create(NewForward(
        name: "a", hostID: host.id, kind: .local, rules: [localRule()]))
    _ = try fixture.forwards.create(NewForward(
        name: "b", hostID: host.id, kind: .dynamic, rules: [ForwardRule(listenPort: 1080)]))
    #expect(try fixture.forwards.list(folderID: nil).count == 2)
    try fixture.hosts.delete(host.id)
    #expect(try fixture.forwards.list(folderID: nil).isEmpty)
}

@Test @MainActor func deletingHostNullifiesJumpReferences() throws {
    let fixture = try StoreFixture()
    let first = try fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try fixture.hosts.create(NewHost(
        label: "b", hostname: "b.example.com", jumpHostID: first.id))
    try fixture.hosts.delete(first.id)
    #expect(try fixture.hosts.get(second.id).jumpHostID == nil)
}

@Test @MainActor func deletingIdentityKeepsHostWithoutCredentials() throws {
    let fixture = try StoreFixture()
    let identity = try fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput(value: "pw")))
    let host = try fixture.hosts.create(NewHost(
        label: "web", hostname: "example.com", identityID: identity.id))
    try fixture.identities.delete(identity.id)
    let fetched = try fixture.hosts.get(host.id)
    #expect(fetched.identityID == nil)
    let secrets = try fixture.hosts.connectionSecrets(for: host.id)
    #expect(secrets.password == nil)
    #expect(secrets.username == "")
}

@Test @MainActor func connectionSecretsResolveUsernames() throws {
    let fixture = try StoreFixture()
    let identity = try fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: SecretInput(value: "pw")))
    let plain = try fixture.hosts.create(NewHost(label: "plain", hostname: "h.example.com"))
    #expect(try fixture.hosts.connectionSecrets(for: plain.id).username == "")
    let linked = try fixture.hosts.create(NewHost(
        label: "linked", hostname: "h.example.com", identityID: identity.id))
    #expect(try fixture.hosts.connectionSecrets(for: linked.id).username == "deploy")
    #expect(try fixture.hosts.connectionSecrets(for: linked.id).password == "pw")
    let overridden = try fixture.hosts.create(NewHost(
        label: "over", hostname: "h.example.com",
        identityID: identity.id, usernameOverride: "root"))
    let resolved = try fixture.hosts.connectionSecrets(for: overridden.id)
    #expect(resolved.username == "root")
    #expect(resolved.password == "pw")
}

@Test @MainActor func hostReorder() throws {
    let fixture = try StoreFixture()
    let first = try fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try fixture.hosts.create(NewHost(label: "b", hostname: "b.example.com"))
    let reordered = try fixture.hosts.reorder([second.id, first.id])
    #expect(reordered.map(\.id) == [second.id, first.id])
    #expect(throws: StoreError.reorderMismatch) { try fixture.hosts.reorder([first.id]) }
}
