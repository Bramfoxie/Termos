import Foundation
import Testing

@testable import TermosStore

private func localRule(_ port: Int = 8080) -> ForwardRule {
    ForwardRule(listenPort: port, destinationHost: "db.internal", destinationPort: 5432)
}

@Test func hostCRUD() async throws {
    let fixture = try StoreFixture()
    let folder = try await fixture.folders.create(NewFolder(name: "prod", kind: .hosts))
    let identity = try await fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: SecretInput.password("pw")))
    let created = try await fixture.hosts.create(NewHost(
        label: "web 1", hostname: "example.com", port: 2222,
        folderID: folder.id, identityID: identity.id,
        tint: 3, startupCommand: "uptime", aiVisible: true))
    #expect(created.label == "web 1")
    #expect(created.port == 2222)
    #expect(created.folderID == folder.id)
    #expect(created.folderName == "prod")
    #expect(created.identityID == identity.id)
    #expect(created.tint == 3)
    #expect(try await fixture.hosts.list(folderID: nil).count == 1)
    #expect(try await fixture.hosts.list(folderID: folder.id).count == 1)
    #expect(try await fixture.hosts.list(folderID: UUID()).isEmpty)
    let updated = try await fixture.hosts.update(created.id, HostEdit(
        label: "web 2", hostname: "example.org", port: 22, tint: nil))
    #expect(updated.label == "web 2")
    #expect(updated.folderID == nil)
    #expect(updated.identityID == nil)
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
    await #expect(throws: StoreError.unknownIdentity) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", identityID: UUID()))
    }
    await #expect(throws: StoreError.unknownHost) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", jumpHostID: UUID()))
    }
    await #expect(throws: StoreError.invalidTint) {
        try await fixture.hosts.create(NewHost(label: "x", hostname: "example.com", tint: 9))
    }
    await #expect(throws: StoreError.recordNotFound) { try await fixture.hosts.get(UUID()) }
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

@Test func deletingIdentityKeepsHostWithoutCredentials() async throws {
    let fixture = try StoreFixture()
    let identity = try await fixture.identities.create(NewIdentity(
        name: "ops", kind: .password, secret: SecretInput.password("pw")))
    let host = try await fixture.hosts.create(NewHost(
        label: "web", hostname: "example.com", identityID: identity.id))
    try await fixture.identities.delete(identity.id)
    let fetched = try await fixture.hosts.get(host.id)
    #expect(fetched.identityID == nil)
    let secrets = try await fixture.hosts.connectionSecrets(for: host.id)
    #expect(secrets.password == nil)
    #expect(secrets.username == "")
}

@Test func connectionSecretsResolveUsernames() async throws {
    let fixture = try StoreFixture()
    let identity = try await fixture.identities.create(NewIdentity(
        name: "ops", username: "deploy", kind: .password, secret: SecretInput.password("pw")))
    let plain = try await fixture.hosts.create(NewHost(label: "plain", hostname: "h.example.com"))
    #expect(try await fixture.hosts.connectionSecrets(for: plain.id).username == "")
    let linked = try await fixture.hosts.create(NewHost(
        label: "linked", hostname: "h.example.com", identityID: identity.id))
    #expect(try await fixture.hosts.connectionSecrets(for: linked.id).username == "deploy")
    #expect(try await fixture.hosts.connectionSecrets(for: linked.id).password == "pw")
    let overridden = try await fixture.hosts.create(NewHost(
        label: "over", hostname: "h.example.com",
        identityID: identity.id, usernameOverride: "root"))
    let resolved = try await fixture.hosts.connectionSecrets(for: overridden.id)
    #expect(resolved.username == "root")
    #expect(resolved.password == "pw")
}

@Test func hostReorder() async throws {
    let fixture = try StoreFixture()
    let first = try await fixture.hosts.create(NewHost(label: "a", hostname: "a.example.com"))
    let second = try await fixture.hosts.create(NewHost(label: "b", hostname: "b.example.com"))
    let reordered = try await fixture.hosts.reorder([second.id, first.id])
    #expect(reordered.map(\.id) == [second.id, first.id])
    await #expect(throws: StoreError.reorderMismatch) { try await fixture.hosts.reorder([first.id]) }
}
