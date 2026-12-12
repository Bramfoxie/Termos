import Foundation

/// Runs blocking file handle calls on a private queue so cooperative threads
/// never block on pipe or disk IO. The handle is only touched on the queue.
final class BackgroundFileIO: @unchecked Sendable {
    private let queue: DispatchQueue
    private let handle: FileHandle

    init(label: String, handle: FileHandle) {
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.handle = handle
    }

    func read(upToCount count: Int) async throws -> Data? {
        try await hop { try self.handle.read(upToCount: count) }
    }

    func write(_ data: Data) async throws {
        try await hop { try self.handle.write(contentsOf: data) }
    }

    func close() {
        queue.sync {
            try? self.handle.close()
        }
    }

    private func hop<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
