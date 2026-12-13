import Foundation

/// Moves secrets from one store to another, one at a time.
///
/// An item leaves the source only after the destination returned the same value. A secret that
/// cannot be read, saved or verified stays where it is and is tried again on the next run.
public struct SecretMigration: Sendable {
    public struct Report: Sendable, Equatable {
        public var moved = 0
        /// Items whose read was not allowed. They are tried again on the next run.
        public var denied = 0
        /// Items left in the source for another reason.
        public var failed = 0

        public var isComplete: Bool { denied == 0 && failed == 0 }
    }

    private let source: any SecretStore
    private let destination: any SecretStore

    public init(from source: any SecretStore, to destination: any SecretStore) {
        self.source = source
        self.destination = destination
    }

    /// True when the source holds at least one item. Reads attributes only, so it never prompts.
    public func hasPendingItems() -> Bool {
        guard let refs = try? source.listReferences() else { return false }
        return !refs.isEmpty
    }

    /// Blocks while the system asks the user for access, so it must not run on the main thread.
    public func run() -> Report {
        var report = Report()
        let refs: Set<UUID>
        do {
            refs = try source.listReferences()
        } catch {
            report.failed += 1
            return report
        }
        for ref in refs.sorted(by: { $0.uuidString < $1.uuidString }) {
            switch move(ref) {
            case .moved: report.moved += 1
            case .gone: break
            case .denied: report.denied += 1
            case .failed: report.failed += 1
            }
        }
        return report
    }

    private enum Outcome {
        case moved, gone, denied, failed
    }

    private func move(_ ref: UUID) -> Outcome {
        let value: String
        do {
            guard let loaded = try source.load(ref) else { return .gone }
            value = loaded
        } catch StoreError.secretAccessDenied {
            return .denied
        } catch {
            return .failed
        }
        do {
            if let existing = try destination.load(ref) {
                guard existing == value else { return .failed }
            } else {
                try destination.save(value, ref: ref)
                guard try destination.load(ref) == value else {
                    try? destination.delete(ref)
                    return .failed
                }
            }
            try source.delete(ref)
            return .moved
        } catch StoreError.secretAccessDenied {
            return .denied
        } catch {
            return .failed
        }
    }
}
