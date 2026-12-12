import Foundation

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]

    public init() {}

    public init(_ seed: [UUID: String] = [:]) {
        values = seed
    }

    @discardableResult
    public func save(_ secret: String, ref: UUID) throws -> UUID {
        lock.lock()
        values[ref] = secret
        lock.unlock()
        return ref
    }

    public func load(_ ref: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[ref]
    }

    public func delete(_ ref: UUID) {
        lock.lock()
        values.removeValue(forKey: ref)
        lock.unlock()
    }

    public func listReferences() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(values.keys)
    }
}
