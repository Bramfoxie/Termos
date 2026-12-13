import Foundation
import TermosSSH
import TermosTerminal

/// The `TerminalIO` of one tab. It outlives the shells behind it, so a reconnected session
/// keeps its terminal view and scrollback.
///
/// Reads pull straight from the current shell: nothing is read from the PTY until the
/// terminal asks, so backpressure reaches the server. Between shells a read waits. Text the
/// session prints itself, such as the reconnect marker, is queued in `inject` and delivered
/// before the next shell output.
///
/// Writes never throw. `TerminalSession` stops sending input after a failed write, which
/// would leave a reconnected tab without a keyboard, so input without a shell is dropped.
public final class SessionTerminalIO: TerminalIO, @unchecked Sendable {
    private enum Step {
        case data(Data)
        case end
        case wait
        case shell(any SSHShell, Int)
    }

    private enum Outcome: Sendable {
        case data(Data)
        case ended
        case interrupted
    }

    private let lock = NSLock()
    private var shell: (any SSHShell)?
    private var generation = 0
    private var injected: [Data] = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var interrupt: CheckedContinuation<Void, Never>?
    private var reading = false
    private var closed = false
    private var size: (cols: Int, rows: Int)
    private var resizeTask: Task<Void, Never>?

    /// Called with the shell generation when that shell's output ends.
    var onShellEnded: (@Sendable (Int) -> Void)?
    /// Called once when the terminal closes the IO.
    var onClosed: (@Sendable () -> Void)?

    init(cols: Int = 80, rows: Int = 24) {
        size = (cols, rows)
    }

    /// The last size the terminal reported.
    public var gridSize: (cols: Int, rows: Int) { lock.withLock { size } }

    public var isClosed: Bool { lock.withLock { closed } }

    public func read() async throws -> Data? {
        try lock.withLock {
            guard !reading else { throw TerminalIOError.concurrentRead }
            reading = true
        }
        defer { lock.withLock { reading = false } }
        while true {
            try Task.checkCancellation()
            let step: Step = lock.withLock {
                if closed { return .end }
                if !injected.isEmpty { return .data(injected.removeFirst()) }
                if let shell { return .shell(shell, generation) }
                return .wait
            }
            switch step {
            case .data(let data):
                return data
            case .end:
                return nil
            case .wait:
                await park()
            case .shell(let shell, let current):
                switch try await race(shell) {
                case .data(let data):
                    return data
                case .interrupted:
                    continue
                case .ended:
                    let ended = lock.withLock {
                        guard generation == current else { return false }
                        self.shell = nil
                        return true
                    }
                    if ended { onShellEnded?(current) }
                }
            }
        }
    }

    /// Reads the shell, but returns early when text is injected or the shell is replaced.
    /// Data that a cancelled read had already taken from the PTY is queued, never dropped.
    private func race(_ shell: any SSHShell) async throws -> Outcome {
        try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask {
                do {
                    guard let data = try await shell.read() else { return .ended }
                    return .data(data)
                } catch is CancellationError {
                    return .interrupted
                } catch SSHError.cancelled {
                    return .interrupted
                } catch {
                    return .ended
                }
            }
            group.addTask { [weak self] in
                await self?.waitForInterrupt()
                return .interrupted
            }
            let first = try await group.next() ?? .interrupted
            group.cancelAll()
            lock.withLock {
                interrupt?.resume()
                interrupt = nil
            }
            var late: Outcome?
            while let other = try await group.next() {
                if case .data = other { late = other }
                if case .ended = other, case .interrupted = first { late = other }
            }
            if Task.isCancelled { throw CancellationError() }
            switch (first, late) {
            case (.data(let data), _):
                return .data(data)
            case (.interrupted, .data(let data)?):
                lock.withLock { injected.append(data) }
                return .interrupted
            case (.interrupted, .ended?):
                return .ended
            default:
                return first
            }
        }
    }

    private func waitForInterrupt() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if Task.isCancelled || closed || !injected.isEmpty { return true }
                    interrupt = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            lock.withLock {
                interrupt?.resume()
                interrupt = nil
            }
        }
    }

    private func park() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if Task.isCancelled || closed || !injected.isEmpty || shell != nil { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            wake()
        }
    }

    private func wake() {
        let (parked, racing) = lock.withLock {
            defer {
                waiter = nil
                interrupt = nil
            }
            return (waiter, interrupt)
        }
        parked?.resume()
        racing?.resume()
    }

    public func write(_ data: Data) async throws {
        guard let shell = lock.withLock({ shell }) else { return }
        try? await shell.write(data)
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        let previous = lock.withLock {
            size = (cols, rows)
            return resizeTask
        }
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let (shell, size) = self.lock.withLock { (self.shell, self.size) }
            try? await shell?.resize(cols: size.cols, rows: size.rows)
        }
        lock.withLock { resizeTask = task }
    }

    public func close() {
        let (shell, notify) = lock.withLock {
            defer {
                closed = true
                self.shell = nil
            }
            return (self.shell, !closed)
        }
        wake()
        if let shell { Task { await shell.close() } }
        if notify { onClosed?() }
    }

    /// Makes `shell` the source of output and input. Returns its generation.
    @discardableResult
    func attach(_ shell: any SSHShell) -> Int {
        let (current, previous) = lock.withLock {
            let previous = self.shell
            generation += 1
            self.shell = closed ? nil : shell
            return (generation, previous)
        }
        wake()
        if let previous { Task { await previous.close() } }
        if isClosed { Task { await shell.close() } }
        return current
    }

    /// Ends the current shell. Its output end is not reported.
    func detach() {
        let shell = lock.withLock {
            let shell = self.shell
            self.shell = nil
            generation += 1
            return shell
        }
        wake()
        if let shell { Task { await shell.close() } }
    }

    /// The current shell, if one is attached.
    var currentShell: (shell: any SSHShell, generation: Int)? {
        lock.withLock { shell.map { ($0, generation) } }
    }

    /// Queues terminal output that does not come from the shell, such as a marker line.
    public func inject(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock {
            var rest = data[...]
            while !rest.isEmpty {
                injected.append(Data(rest.prefix(terminalChunkLimit)))
                rest = rest.dropFirst(terminalChunkLimit)
            }
        }
        wake()
    }
}
