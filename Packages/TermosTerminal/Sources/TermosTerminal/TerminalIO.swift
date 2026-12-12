import Foundation

/// The byte source and sink a terminal session is attached to.
///
/// The app adapts an SSH shell to this protocol. `LocalProcessIO` in this
/// package is a PTY backed implementation for tests, previews and benchmarks.
///
/// Contract for producers: never drop bytes and never buffer unboundedly.
/// A consumer may stop pulling `output` for an arbitrary time while its feed
/// queue is full. When that happens the producer applies upstream
/// backpressure (pause PTY or socket reads) instead of accumulating memory.
/// See `PausableTerminalIO` for the hook the session uses to request this.
public protocol TerminalIO: Sendable {
    /// Bytes coming from the remote or local process, in arrival order.
    /// The stream finishes when the process exits or `close` runs.
    var output: AsyncStream<Data> { get }

    /// Bytes going to the process, such as user keystrokes. Queued and
    /// written in order without blocking the caller.
    func write(_ data: Data)

    /// Reports the current grid size so the process can follow it.
    func resize(cols: Int, rows: Int)

    /// Ends the session: stops the process, finishes `output`, releases the
    /// PTY or connection. Safe to call more than once.
    func close()
}

/// Optional flow control for a `TerminalIO` producer.
///
/// The session pauses output while its bounded feed queue is full and resumes
/// when the queue drains. A producer that conforms stops its reads on pause,
/// so a flood parks in kernel buffers (and throttles the writer) instead of
/// in user memory. A producer without this conformance is only stopped by the
/// session no longer pulling `output`, which bounds nothing on its own.
public protocol PausableTerminalIO: TerminalIO {
    /// Stops producing `output` bytes until resumed with `false`. Calls nest
    /// by simple last-value-wins: only the latest value applies.
    func setOutputPaused(_ paused: Bool)
}
