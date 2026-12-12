import Foundation

/// The byte source and sink a terminal session attaches to.
///
/// The app adapts an SSH shell to this protocol. `LocalProcessIO` in this
/// package is a PTY backed implementation for tests, previews and benchmarks.
///
/// Pull based: the session calls `read` only when its bounded queue has
/// room, so backpressure is structural and no unbounded buffer can form
/// between source and terminal. A producer applies upstream pressure
/// instead (pause PTY or socket reads) and never drops bytes.
public protocol TerminalIO: Sendable {
    /// Returns the next chunk, suspends while none is available, and returns
    /// nil at end of stream. Chunks arrive in order and are never empty.
    /// Throws `TerminalIOError` on transport failure; a task cancelled
    /// while parked throws `CancellationError`.
    func read() async throws -> Data?

    /// Bytes going to the process, such as user keystrokes. Queued and
    /// written in order without blocking the caller.
    func write(_ data: Data)

    /// Reports the current grid size so the process can follow it.
    func resize(cols: Int, rows: Int)

    /// Ends the session: stops the process, wakes a parked reader with nil,
    /// and releases the PTY or connection. Safe to call more than once.
    func close()
}

/// Failures a `TerminalIO` reader can report.
///
/// Cancellation uses `CancellationError`, and a local child exit status
/// stays on `LocalProcessIO.exitCode`; neither is mixed in here.
public enum TerminalIOError: Error, Sendable, Equatable {
    /// The source ended from the outside, usually `close` racing a read.
    case closed
    /// The transport failed; the message names the cause.
    case transport(String)
}
