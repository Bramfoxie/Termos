import Foundation

/// One-shot wait until a nonblocking descriptor can be read or written.
/// finish may come from any thread and wins over a later event.
///
/// No continuation is resumed while a lock is held: Task.cancel holds the
/// task's status lock while its cancellation handlers run, and resuming the
/// task waits for that lock, so a handler that takes the same lock would
/// deadlock.
final class DescriptorWaiter: @unchecked Sendable {
    enum Kind { case read, write }

    let kind: Kind
    private let lock = NSLock()
    private var result: Result<Void, any Error>?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var source: (any DispatchSourceProtocol)?

    init(_ kind: Kind) {
        self.kind = kind
    }

    /// Starts watching a private copy of fd. Call it under the lock that
    /// guards fd, so fd cannot be closed and reused before the copy exists.
    /// Never resumes anything, so it is safe under any lock.
    func arm(fd: Int32) {
        lock.withLock {
            guard result == nil, source == nil else { return }
            // The source owns its descriptor until the kernel removes the
            // event registration, so the caller may close fd at any time.
            let watched = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard watched >= 0 else {
                result = .failure(SSHError.unknown(text: "Cannot watch descriptor"))
                return
            }
            let source: any DispatchSourceProtocol
            switch kind {
            case .read: source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: .global())
            case .write: source = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: .global())
            }
            source.setCancelHandler { Darwin.close(watched) }
            source.setEventHandler { [weak self] in self?.finish(.success(())) }
            self.source = source
            source.resume()
        }
    }

    /// Hands over the continuation of an armed waiter. Call it without
    /// holding any lock.
    func wait(_ continuation: CheckedContinuation<Void, any Error>) {
        let early = lock.withLock { () -> Result<Void, any Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    /// arm followed by wait, for callers that hold no lock around fd.
    func start(fd: Int32, continuation: CheckedContinuation<Void, any Error>) {
        arm(fd: fd)
        wait(continuation)
    }

    func finish(_ result: Result<Void, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            source?.cancel()
            source = nil
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }
}
