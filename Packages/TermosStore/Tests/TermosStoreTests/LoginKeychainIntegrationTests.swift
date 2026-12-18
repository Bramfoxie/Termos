import Foundation
import Testing

@testable import TermosStore

/// True when the real login keychain accepts an item of a unique service and gives it back.
/// Anything else, such as a locked keychain or a session without a user interface, skips the tests.
let loginKeychainUsable: Bool = {
    guard ProcessInfo.processInfo.environment["TERMOS_STORE_SKIP_LOGIN_KEYCHAIN"] != "1" else { return false }
    let store = LoginKeychainSecretStore(service: uniqueLoginService())
    let ref = UUID()
    defer { try? store.delete(ref) }
    do {
        try store.save("probe", ref: ref)
        return try store.load(ref) == "probe"
    } catch {
        return false
    }
}()

func uniqueLoginService() -> String {
    "com.termos.app.store-tests.login.\(UUID().uuidString)"
}

/// Removes the given items and records an issue when the service still lists one.
func cleanUpLoginService(_ store: LoginKeychainSecretStore, _ refs: [UUID]) {
    for ref in refs { try? store.delete(ref) }
    let left = (try? store.listReferences()) ?? []
    #expect(left.isEmpty, "The test left items in its keychain service")
}

@Suite(.enabled(if: loginKeychainUsable, "The login keychain is not usable in this session"))
struct LoginKeychainIntegrationTests {
    @Test func roundTrip() throws {
        let store = LoginKeychainSecretStore(service: uniqueLoginService())
        let ref = UUID()
        defer { cleanUpLoginService(store, [ref]) }
        #expect(try store.load(ref) == nil)
        try store.save("s3cret \u{1F511} value", ref: ref)
        #expect(try store.load(ref) == "s3cret \u{1F511} value")
        try store.save("updated", ref: ref)
        #expect(try store.load(ref) == "updated")
        #expect(try store.listReferences() == [ref])
        #expect(try store.creationDate(of: ref) != nil)
        try store.delete(ref)
        #expect(try store.load(ref) == nil)
        #expect(try store.listReferences().isEmpty)
    }

    @Test func servicesDoNotSeeEachOther() throws {
        let first = LoginKeychainSecretStore(service: uniqueLoginService())
        let second = LoginKeychainSecretStore(service: uniqueLoginService())
        let ref = UUID()
        defer {
            cleanUpLoginService(first, [ref])
            cleanUpLoginService(second, [ref])
        }
        try first.save("one", ref: ref)
        #expect(try second.load(ref) == nil)
        #expect(try second.listReferences().isEmpty)
        try second.delete(ref)
        #expect(try first.load(ref) == "one")
    }

    @Test func probeOfAFreshServiceFindsNothingAndLeavesNothing() throws {
        let store = LoginKeychainSecretStore(service: uniqueLoginService())
        defer { cleanUpLoginService(store, []) }
        #expect(SecretStoreProbe.run(store) == .available)
        #expect(try store.listReferences().isEmpty)
    }
}
