import Foundation

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]
    private var dates: [UUID: Date] = [:]

    public init() {}

    public init(_ seed: [UUID: String] = [:]) {
        values = seed
        let now = Date()
        for key in seed.keys { dates[key] = now }
    }

    @discardableResult
    public func save(_ secret: String, ref: UUID) throws -> UUID {
        lock.lock()
        values[ref] = secret
        dates[ref] = Date()
        lock.unlock()
        return ref
    }

    public func load(_ ref: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[ref]
    }

    public func delete(_ ref: UUID) throws {
        lock.lock()
        values.removeValue(forKey: ref)
        dates.removeValue(forKey: ref)
        lock.unlock()
    }

    public func listReferences() throws -> Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(values.keys)
    }

    public func creationDate(of ref: UUID) throws -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return dates[ref]
    }
}
