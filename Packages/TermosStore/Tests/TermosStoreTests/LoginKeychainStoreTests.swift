import Foundation
import Security
import Testing

@testable import TermosStore

private let service = "com.termos.app.login.tests"

private func makeStore(_ client: FakeKeychainClient, service: String = service) -> LoginKeychainSecretStore {
    LoginKeychainSecretStore(service: service, client: client)
}

@Test func loginStoreRoundTrip() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    let ref = UUID()
    #expect(try store.load(ref) == nil)
    try store.save("one", ref: ref)
    #expect(try store.load(ref) == "one")
    try store.save("two", ref: ref)
    #expect(try store.load(ref) == "two")
    #expect(try store.listReferences() == [ref])
    #expect(try store.creationDate(of: ref) != nil)
    try store.delete(ref)
    #expect(try store.load(ref) == nil)
    try store.delete(ref)
    #expect(client.itemCount == 0)
}

@Test func loginStoreUsesTheFileBasedKeychain() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    let ref = UUID()
    try store.save("value", ref: ref)
    _ = try store.load(ref)
    _ = try store.listReferences()
    try store.delete(ref)
    for query in client.recordedQueries {
        #expect(query[kSecUseDataProtectionKeychain as String] == nil)
        #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(query[kSecAttrService as String] as? String == service)
    }
    let accessible = client.recordedQueries.first?[kSecAttrAccessible as String] as? String
    #expect(accessible == kSecAttrAccessibleWhenUnlocked as String)
}

@Test func dataProtectionStoreKeepsItsQueryShape() throws {
    let client = FakeKeychainClient()
    let store = KeychainSecretStore(service: service, client: client)
    let ref = UUID()
    try store.save("value", ref: ref)
    _ = try store.load(ref)
    _ = try store.listReferences()
    for query in client.recordedQueries {
        #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
    }
    let accessible = client.recordedQueries.first?[kSecAttrAccessible as String] as? String
    #expect(accessible == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
}

@Test func loginStoreNeverReadsDataWhenListing() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    try store.save("value", ref: UUID())
    _ = try store.listReferences()
    _ = try store.creationDate(of: UUID())
    let reads = client.recordedQueries.suffix(2)
    for query in reads {
        #expect(query[kSecReturnData as String] == nil)
    }
}

@Test func loginStoreStaysInsideItsService() throws {
    let client = FakeKeychainClient()
    let foreign = UUID()
    client.seed(service: "com.example.other", account: foreign.uuidString, value: "foreign")
    let store = makeStore(client)
    let own = UUID()
    try store.save("own", ref: own)
    #expect(try store.listReferences() == [own])
    #expect(try store.load(foreign) == nil)
    try store.delete(foreign)
    #expect(client.storedValue(service: "com.example.other", account: foreign.uuidString) == "foreign")
}

@Test func loginStoreIgnoresItemsWithForeignAccounts() throws {
    let client = FakeKeychainClient()
    client.seed(service: service, account: "not-a-uuid", value: "x")
    let store = makeStore(client)
    #expect(try store.listReferences().isEmpty)
}

@Test(arguments: [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired, errSecInvalidOwnerEdit])
func deniedReadIsNotAMissingSecret(status: OSStatus) throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    let ref = UUID()
    try store.save("kept", ref: ref)
    client.answer(.copyData, with: status)
    #expect(throws: StoreError.secretAccessDenied) { try store.load(ref) }
    client.answer(.copyData, with: nil)
    #expect(try store.load(ref) == "kept")
}

@Test func missingReadIsNilNotAnError() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    client.answer(.copyData, with: errSecItemNotFound)
    #expect(try store.load(UUID()) == nil)
}

@Test func deniedOverwriteKeepsTheStoredItem() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    let ref = UUID()
    try store.save("original", ref: ref)
    client.answer(.update, with: errSecAuthFailed)
    #expect(throws: StoreError.secretAccessDenied) { try store.save("replacement", ref: ref) }
    client.answer(.update, with: nil)
    #expect(try store.load(ref) == "original")
    #expect(client.itemCount == 1)
}

@Test(arguments: [errSecAuthFailed, errSecInvalidOwnerEdit])
func deniedDeleteKeepsTheStoredItem(status: OSStatus) throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    let ref = UUID()
    try store.save("original", ref: ref)
    client.answer(.delete, with: status)
    client.answer(.deleteByReference, with: status)
    #expect(throws: StoreError.secretAccessDenied) { try store.delete(ref) }
    client.answer(.delete, with: nil)
    #expect(try store.load(ref) == "original")
}

@Test func aRefusedOwnerDeletesTheItemByReference() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    let ref = UUID()
    try store.save("original", ref: ref)
    client.answer(.delete, with: errSecInvalidOwnerEdit)
    try store.delete(ref)
    #expect(client.itemCount == 0)
}

@Test(arguments: [errSecMissingEntitlement, errSecNotAvailable, errSecNoSuchKeychain, errSecNoDefaultKeychain])
func unusableKeychainIsUnavailable(status: OSStatus) throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    client.answer(.add, with: status)
    client.answer(.copyData, with: status)
    client.answer(.copyAttributes, with: status)
    client.answer(.delete, with: status)
    #expect(throws: StoreError.secretStoreUnavailable) { try store.save("v", ref: UUID()) }
    #expect(throws: StoreError.secretStoreUnavailable) { try store.load(UUID()) }
    #expect(throws: StoreError.secretStoreUnavailable) { try store.listReferences() }
    #expect(throws: StoreError.secretStoreUnavailable) { try store.delete(UUID()) }
}

@Test func otherStatusesMapToTheOperationError() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    client.answer(.add, with: errSecIO)
    client.answer(.copyData, with: errSecIO)
    client.answer(.copyAttributes, with: errSecIO)
    client.answer(.delete, with: errSecIO)
    #expect(throws: StoreError.secretWriteFailed) { try store.save("v", ref: UUID()) }
    #expect(throws: StoreError.secretReadFailed) { try store.load(UUID()) }
    #expect(throws: StoreError.secretListFailed) { try store.listReferences() }
    #expect(throws: StoreError.secretDeleteFailed) { try store.delete(UUID()) }
}

@Test func dataProtectionStoreMapsErrorsTheSameWay() throws {
    let client = FakeKeychainClient()
    let store = KeychainSecretStore(service: service, client: client)
    client.answer(.add, with: errSecMissingEntitlement)
    client.answer(.copyData, with: errSecAuthFailed)
    #expect(throws: StoreError.secretStoreUnavailable) { try store.save("v", ref: UUID()) }
    #expect(throws: StoreError.secretAccessDenied) { try store.load(UUID()) }
}

@Test func unreadableDataIsAReadFailure() throws {
    let client = FakeKeychainClient()
    let ref = UUID()
    client.seed(service: service, account: ref.uuidString, value: "x")
    let store = makeStore(client)
    client.answer(.copyData, with: errSecSuccess)
    #expect(throws: StoreError.secretReadFailed) { try store.load(ref) }
}

@Test func errorsCarryNoSecretText() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    client.answer(.add, with: errSecIO)
    do {
        try store.save("hunter2-secret", ref: UUID())
        Issue.record("save should fail")
    } catch {
        #expect(!String(describing: error).contains("hunter2"))
        #expect(!String(reflecting: error).contains("hunter2"))
    }
}

@Test func probeTellsAvailableFromUnavailableFromFailed() throws {
    let client = FakeKeychainClient()
    let store = makeStore(client)
    #expect(SecretStoreProbe.run(store) == .available)
    client.answer(.copyAttributes, with: errSecMissingEntitlement)
    #expect(SecretStoreProbe.run(store) == .unavailable)
    client.answer(.copyAttributes, with: errSecIO)
    #expect(SecretStoreProbe.run(store) == .failed)
    client.answer(.copyAttributes, with: errSecInteractionNotAllowed)
    #expect(SecretStoreProbe.run(store) == .failed)
}

@Test func probeFindsAMissingEntitlementThatAnEmptyListingHides() throws {
    let client = FakeKeychainClient()
    let store = KeychainSecretStore(service: service, client: client)
    client.answer(.add, with: errSecMissingEntitlement)
    #expect(SecretStoreProbe.run(store) == .unavailable)
    #expect(client.itemCount == 0)
}

@Test func probeLeavesNothingBehind() throws {
    let client = FakeKeychainClient()
    #expect(SecretStoreProbe.run(makeStore(client)) == .available)
    #expect(client.itemCount == 0)
    #expect(client.recordedQueries.allSatisfy { $0[kSecAttrService as String] as? String == service })
}

@Test func probeReportsAnItemItCouldNotRemove() throws {
    let client = FakeKeychainClient()
    client.answer(.delete, with: errSecIO)
    #expect(SecretStoreProbe.run(makeStore(client)) == .failed)
}
