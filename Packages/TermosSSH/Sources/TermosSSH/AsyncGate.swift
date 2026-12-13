import Foundation

/// Counting gate that admits waiters in arrival order. A cancelled waiter
/// leaves the queue at once and never holds a slot.
final class AsyncGate: @unchecked Sendable {
    enum AdmissionError: Error {
        case full, deadline
    }

    private let lock = NSLock()
    private var available: Int
    private let maximumWaiting: Int?
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    var waitingCount: Int { lock.withLock { waiters.count } }

    init(capacity: Int, maximumWaiting: Int? = nil) {
        available = max(1, capacity)
        self.maximumWaiting = maximumWaiting
    }

    func acquire(until deadline: ContinuousClock.Instant? = nil) async throws {
        let id = UUID()
        let expiry = deadline.map { end in
            Task {
                do {
                    try await Task.sleep(until: end, clock: .continuous)
                    withdraw(id, error: AdmissionError.deadline)
                } catch {}
            }
        }
        defer { expiry?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if let deadline, ContinuousClock.now >= deadline {
                    lock.unlock()
                    continuation.resume(throwing: AdmissionError.deadline)
                } else if available > 0 && waiters.isEmpty {
                    available -= 1
                    lock.unlock()
                    continuation.resume()
                } else if let maximumWaiting, waiters.count >= maximumWaiting {
                    lock.unlock()
                    continuation.resume(throwing: AdmissionError.full)
                } else {
                    waiters.append((id, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            withdraw(id, error: CancellationError())
        }
    }

    private func withdraw(_ id: UUID, error: any Error) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return waiters.remove(at: index).continuation
        }
        waiter?.resume(throwing: error)
    }

    func release() {
        let next = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard !waiters.isEmpty else {
                available += 1
                return nil
            }
            return waiters.removeFirst().continuation
        }
        next?.resume()
    }

    func withSlot<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
        try await acquire()
        defer { release() }
        return try await body()
    }
}
