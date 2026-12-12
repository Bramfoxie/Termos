import Foundation
import Synchronization

/// Runs the output pipeline between one `TerminalIO` and one terminal.
///
/// The read loop can replenish the queue while the consumer parses a slice.
/// When the queue fills, the reader waits instead of
/// pulling, which applies backpressure to the source through `read`.
actor FeedPump {
    typealias Sink = @Sendable (Data) -> Void
    private static let frameBudget: UInt64 = 4_000_000
    private static let steadyStateSlice = 128 * 1024

    private var coalescer: FeedCoalescer
    private let consumer: Consumer
    private let now: @Sendable () -> UInt64
    private var tap: TerminalByteTap?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var finished = false
    private var flushing = false
    private var frameRemaining: UInt64 = 0
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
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

    init(
        coalescer: FeedCoalescer = FeedCoalescer(),
        now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sink: @escaping Sink,
        tap: TerminalByteTap? = nil
    ) {
        self.coalescer = coalescer
        self.consumer = Consumer(sink: sink)
        self.now = now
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
        if frameRemaining > 0, !flushing, bufferedBytes >= Self.steadyStateSlice {
            flushing = true
            Task { await flush(draining: false, minimumBytes: Self.steadyStateSlice) }
        }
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
    func abort() async {
        stopped.withLock { $0 = true }
        finished = true
        coalescer = FeedCoalescer()
        tap = nil
        resumeWaiters(with: CancellationError())
        await waitForFlush()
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

    func flushTick() async {
        frameRemaining = Self.frameBudget
        guard !flushing else { return }
        flushing = true
        await flush(draining: false, minimumBytes: 1)
    }

    private func flush(draining: Bool, minimumBytes: Int) async {
        defer {
            flushing = false
            let waiters = flushWaiters
            flushWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        while !finished, !cancelled, draining || frameRemaining > 0,
              bufferedBytes >= minimumBytes, let batch = coalescer.flush() {
            if !coalescer.pauseRequested, !waiters.isEmpty {
                resumeWaiters(with: nil)
            }
            let cost = await consumer.feed(batch, tap: tap, now: now, cancelled: { self.cancelled })
            frameRemaining -= min(frameRemaining, cost)
        }
    }

    /// Feeds everything still queued, ignoring the frame cadence. Runs at
    /// end of stream so no byte is left behind.
    func drainRemaining() async {
        await waitForFlush()
        flushing = true
        await flush(draining: true, minimumBytes: 1)
    }

    private func waitForFlush() async {
        while flushing {
            await withCheckedContinuation { flushWaiters.append($0) }
        }
    }

    private actor Consumer {
        let sink: Sink

        init(sink: @escaping Sink) { self.sink = sink }

        func feed(
            _ batch: Data, tap: TerminalByteTap?, now: @Sendable () -> UInt64,
            cancelled: @Sendable () -> Bool
        ) -> UInt64 {
            guard !cancelled() else { return 0 }
            tap?(batch)
            let started = now()
            if !cancelled() { sink(batch) }
            return now() &- started
        }
    }
}
