import Foundation
import Testing

@testable import TermosStore

private func keychainEnabled() -> Bool {
    ProcessInfo.processInfo.environment["TERMOS_STORE_TEST_KEYCHAIN"] == "1"
}

private func uniqueService() -> String {
    "com.termos.app.store-tests.\(UUID().uuidString)"
}

private func cleanup(_ store: KeychainSecretStore) throws {
    for ref in try store.listReferences() {
        store.delete(ref)
    }
    #expect(try store.listReferences().isEmpty)
}

@Test func keychainRoundTrip() async throws {
    guard keychainEnabled() else { return }
    let store = KeychainSecretStore(service: uniqueService())
    defer { try? cleanup(store) }
    let ref = UUID()
    try store.save("s3cret", ref: ref)
    #expect(store.load(ref) == "s3cret")
    try store.save("updated", ref: ref)
    #expect(store.load(ref) == "updated")
    #expect(try store.listReferences().contains(ref))
    store.delete(ref)
    #expect(store.load(ref) == nil)
}

@Test func keychainListsAndCleansEverything() async throws {
    guard keychainEnabled() else { return }
    let store = KeychainSecretStore(service: uniqueService())
    defer { try? cleanup(store) }
    #expect(store.load(UUID()) == nil)
    let first = UUID()
    let second = UUID()
    try store.save("one", ref: first)
    try store.save("two", ref: second)
    #expect(try store.listReferences() == [first, second])
    store.delete(first)
    store.delete(second)
    #expect(try store.listReferences().isEmpty)
}

@Test func inMemoryStoreRoundTrip() async throws {
    let store = InMemorySecretStore()
    let ref = UUID()
    #expect(store.load(ref) == nil)
    try store.save("value", ref: ref)
    #expect(store.load(ref) == "value")
    #expect(try store.listReferences() == [ref])
    store.delete(ref)
    #expect(store.load(ref) == nil)
    #expect(try store.listReferences().isEmpty)
}
