import Foundation

/// Counting semaphore with FIFO wake-up whose waiters leave when their task
/// is cancelled.
final class AsyncSemaphore: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let resume: @Sendable (Error?) -> Void
    }

    private let lock = NSLock()
    private var value: Int
    private var waiters: [Waiter] = []
    private var nextID: UInt64 = 0

    init(value: Int) {
        self.value = max(1, value)
    }

    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    func acquire() async throws {
        let id = lock.withLock {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if value > 0 {
                    value -= 1
                    lock.unlock()
                    continuation.resume()
                } else if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(
                        Waiter(id: id) { error in
                            if let error {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume()
                            }
                        }
                    )
                    lock.unlock()
                }
            }
        } onCancel: {
            let waiter: Waiter? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                return waiters.remove(at: index)
            }
            waiter?.resume(CancellationError())
        }
    }

    /// For cleanup that must run after its task was cancelled.
    func acquireIgnoringCancellation() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if value > 0 {
                value -= 1
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(Waiter(id: 0) { _ in continuation.resume() })
                lock.unlock()
            }
        }
    }

    func release() {
        let next: Waiter? = lock.withLock {
            if waiters.isEmpty {
                value += 1
                return nil
            }
            return waiters.removeFirst()
        }
        next?.resume(nil)
    }
}
