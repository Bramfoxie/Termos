import Foundation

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
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(coalescer: FeedCoalescer = FeedCoalescer(), sink: @escaping Sink, tap: TerminalByteTap? = nil) {
        self.coalescer = coalescer
        self.sink = sink
        self.tap = tap
    }

    var pauseRequested: Bool {
        coalescer.pauseRequested
    }

    func setTap(_ tap: TerminalByteTap?) {
        self.tap = tap
    }

    func append(_ chunk: Data) {
        coalescer.append(chunk)
    }

    /// Parks the reader while the queue is full. Returns immediately
    /// otherwise, so the reader only pulls when there is room.
    func waitForRoom() async {
        guard coalescer.pauseRequested else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    /// Feeds at most one batch to the terminal, on the caller's thread.
    func flushTick() {
        guard let batch = coalescer.flush() else { return }
        if let tap {
            tap(batch)
        }
        sink(batch)
        if !coalescer.pauseRequested, !waiters.isEmpty {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }
    }
}
