public protocol DomainError: Error, Sendable {
    var code: String { get }
    var messageKey: String { get }
}
