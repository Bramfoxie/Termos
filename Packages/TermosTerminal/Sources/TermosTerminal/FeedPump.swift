import Foundation
import Synchronization

/// Runs the output pipeline between one `TerminalIO` and one terminal.
///
/// The read loop appends each chunk and the frame timer drains at most one
/// batch per tick. When the queue fills, the reader waits instead of
/// pulling, which applies backpressure to the source through `read`.
actor FeedPump {
    typealias Sink = @Sendable (Data) -> Void

    private var coalescer: FeedCoalescer
    private let sink: Sink
    private var tap: TerminalByteTap?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var finished = false
    private nonisolated let inFlight = Mutex(false)
    private nonisolated let stopped = Mutex(false)
    var waiting: Bool { !waiters.isEmpty }
    private(set) var highWater = 0
    private nonisolated var cancelled: Bool { stopped.withLock { $0 } }

    nonisolated func cancel() {
        stopped.withLock { $0 = true }
        Task { await abort() }
    }

    @discardableResult nonisolated func scheduleTick() -> Bool {
        guard !cancelled, inFlight.withLock({ busy in
            guard !busy else { return false }
            busy = true
            return true
        }) else { return false }
        Task {
            await flushTick()
            inFlight.withLock { $0 = false }
        }
        return true
    }

    init(coalescer: FeedCoalescer = FeedCoalescer(), sink: @escaping Sink, tap: TerminalByteTap? = nil) {
        self.coalescer = coalescer
        self.sink = sink
        self.tap = tap
    }

    var pauseRequested: Bool {
        coalescer.pauseRequested
    }

    /// Buffered but unfed bytes. Test hook for the memory bound.
    var bufferedBytes: Int {
        coalescer.bufferedBytes
    }

    /// Whether the pump already ran to completion.
    var isFinished: Bool {
        finished
    }

    func setTap(_ tap: TerminalByteTap?) {
        self.tap = tap
    }

    func append(_ chunk: Data) {
        guard !finished, !cancelled, !coalescer.pauseRequested, chunk.count <= terminalChunkLimit else { return }
        coalescer.append(chunk)
        highWater = max(highWater, bufferedBytes)
    }

    /// Parks the reader while the queue is full. Returns immediately
    /// otherwise, so the reader only pulls when there is room. Throws when
    /// the pump is aborted, and promptly when the waiting task is cancelled.
    func waitForRoom() async throws {
        guard !finished, !cancelled else { throw CancellationError() }
        guard coalescer.pauseRequested else { return }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    /// Wakes one parked reader with cancellation. The waiter is removed
    /// first, so a racing abort or flush can never resume it twice.
    private func cancelWaiter(_ id: UUID) {
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(throwing: CancellationError())
        }
    }

    /// Marks the pipeline finished and wakes every parked reader. After
    /// this, ticks are ignored and reads must end.
    func abort() {
        stopped.withLock { $0 = true }
        finished = true
        coalescer = FeedCoalescer()
        tap = nil
        resumeWaiters(with: CancellationError())
    }

    /// Marks the pipeline finished after a graceful drain. Parked readers
    /// resume normally so the reader can observe the drained state.
    func finish() {
        guard !finished else { return }
        finished = true
        resumeWaiters(with: nil)
    }

    private func resumeWaiters(with error: Error?) {
        guard !waiters.isEmpty else { return }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values {
            if let error {
                waiter.resume(throwing: error)
            } else {
                waiter.resume()
            }
        }
    }

    func flushTick() {
        guard !finished, !cancelled else { return }
        guard let batch = coalescer.flush() else { return }
        if let tap {
            tap(batch)
        }
        if !cancelled { sink(batch) }
        if !coalescer.pauseRequested, !waiters.isEmpty {
            resumeWaiters(with: nil)
        }
    }

    /// Feeds everything still queued, ignoring the frame cadence. Runs at
    /// end of stream so no byte is left behind.
    func drainRemaining() {
        while !finished, !cancelled, !coalescer.isEmpty {
            flushTick()
        }
    }
}
