import Foundation

/// One-shot wait until a nonblocking descriptor can be read or written.
/// finish may come from any thread and wins over a later event.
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

    func start(fd: Int32, continuation: CheckedContinuation<Void, any Error>) {
        lock.withLock {
            if let result {
                continuation.resume(with: result)
                return
            }
            // The source owns its descriptor until the kernel removes the
            // event registration, so the caller may close fd at any time.
            let watched = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard watched >= 0 else {
                continuation.resume(throwing: SSHError.unknown(text: "Cannot watch descriptor"))
                return
            }
            let source: any DispatchSourceProtocol
            switch kind {
            case .read: source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: .global())
            case .write: source = DispatchSource.makeWriteSource(fileDescriptor: watched, queue: .global())
            }
            source.setCancelHandler { Darwin.close(watched) }
            source.setEventHandler { [weak self] in self?.finish(.success(())) }
            self.continuation = continuation
            self.source = source
            source.resume()
        }
    }

    func finish(_ result: Result<Void, any Error>) {
        lock.withLock {
            guard self.result == nil else { return }
            self.result = result
            source?.cancel()
            source = nil
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}
