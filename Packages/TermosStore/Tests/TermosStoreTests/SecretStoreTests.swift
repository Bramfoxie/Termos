import Foundation
import Testing

@testable import TermosStore

private func keychainBackendAvailable() -> Bool {
    guard ProcessInfo.processInfo.environment["TERMOS_STORE_TEST_KEYCHAIN"] == "1" else { return false }
    let probe = KeychainSecretStore(service: uniqueService())
    do {
        let ref = UUID()
        try probe.save("probe", ref: ref)
        try probe.delete(ref)
        return true
    } catch StoreError.secretStoreUnavailable {
        return false
    } catch {
        return true
    }
}

private func uniqueService() -> String {
    "com.termos.app.store-tests.\(UUID().uuidString)"
}

private func cleanup(_ store: KeychainSecretStore) throws {
    for ref in try store.listReferences() {
        try store.delete(ref)
    }
    #expect(try store.listReferences().isEmpty)
}

@Test func keychainRoundTrip() async throws {
    guard keychainBackendAvailable() else { return }
    let store = KeychainSecretStore(service: uniqueService())
    defer { try? cleanup(store) }
    let ref = UUID()
    try store.save("s3cret", ref: ref)
    #expect(try store.load(ref) == "s3cret")
    try store.save("updated", ref: ref)
    #expect(try store.load(ref) == "updated")
    #expect(try store.listReferences().contains(ref))
    try store.delete(ref)
    #expect(try store.load(ref) == nil)
}

@Test func keychainListsAndCleansEverything() async throws {
    guard keychainBackendAvailable() else { return }
    let store = KeychainSecretStore(service: uniqueService())
    defer { try? cleanup(store) }
    #expect(try store.load(UUID()) == nil)
    let first = UUID()
    let second = UUID()
    try store.save("one", ref: first)
    try store.save("two", ref: second)
    #expect(try store.listReferences() == [first, second])
    try store.delete(first)
    try store.delete(second)
    #expect(try store.listReferences().isEmpty)
}

@Test func inMemoryStoreRoundTrip() async throws {
    let store = InMemorySecretStore()
    let ref = UUID()
    #expect(try store.load(ref) == nil)
    try store.save("value", ref: ref)
    #expect(try store.load(ref) == "value")
    #expect(try store.listReferences() == [ref])
    try store.delete(ref)
    #expect(try store.load(ref) == nil)
    #expect(try store.listReferences().isEmpty)
}
