import Testing

@testable import TermosCore

private struct StubError: DomainError {
    let code = "stub.failure"
    let messageKey = "stub.failure.message"
}

@Test func exposesCodeAndMessageKey() {
    let error = StubError()
    #expect(error.code == "stub.failure")
    #expect(error.messageKey == "stub.failure.message")
}
