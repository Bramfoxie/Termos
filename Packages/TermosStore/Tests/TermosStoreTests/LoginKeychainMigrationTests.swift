import Foundation
import Testing

@testable import TermosStore

@Suite(.enabled(if: loginKeychainUsable, "The login keychain is not usable in this session"))
struct LoginKeychainMigrationTests {
    @Test func migrationToAnotherServiceVerifiesAndRemoves() throws {
        let source = LoginKeychainSecretStore(service: uniqueLoginService())
        let destination = LoginKeychainSecretStore(service: uniqueLoginService())
        let refs = [UUID(), UUID()]
        defer {
            cleanUpLoginService(source, refs)
            cleanUpLoginService(destination, refs)
        }
        try source.save("a", ref: refs[0])
        try source.save("b", ref: refs[1])
        let report = SecretMigration(from: source, to: destination).run()
        #expect(report.moved == 2 && report.isComplete)
        #expect(try source.listReferences().isEmpty)
        #expect(try destination.load(refs[0]) == "a")
        #expect(try destination.load(refs[1]) == "b")
    }
}
