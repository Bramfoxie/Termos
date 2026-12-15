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
/// A write fails with the shell's error, and `TerminalSession` keeps sending later input.
/// Input while no shell is attached, such as during a reconnect, is dropped.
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
    private var interrupt: CheckedContinuation<Outcome, Never>?
    /// The one shell read in flight for a generation, and its result once it completes.
    private var shellRead: (generation: Int, result: Outcome?)?
    /// The task of the shell read in flight, cancelled when its result is no longer wanted.
    private var readTask: Task<Void, Never>?
    private var reading = false
    private var closed = false
    private var inputGeneration: Int?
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
                switch try await race(shell, generation: current) {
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

    /// Waits for the shell's output, but returns early when text is injected or the shell is
    /// replaced. Injected text leaves the shell read pending, and the next call picks up its
    /// result. A replaced or closed shell, or a cancelled caller, cancels the shell read.
    private func race(_ shell: any SSHShell, generation current: Int) async throws -> Outcome {
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                let (now, start): (Outcome?, Bool) = lock.withLock {
                    if Task.isCancelled || closed || !injected.isEmpty || generation != current {
                        return (.interrupted, false)
                    }
                    if let pending = shellRead, pending.generation == current {
                        if let result = pending.result {
                            shellRead = nil
                            return (result, false)
                        }
                        interrupt = continuation
                        return (nil, false)
                    }
                    shellRead = (current, nil)
                    interrupt = continuation
                    return (nil, true)
                }
                if let now { continuation.resume(returning: now) }
                if start {
                    let task = Task { [weak self] in
                        let result = await Self.readOnce(shell)
                        self?.finishRead(result, generation: current)
                    }
                    lock.withLock {
                        if shellRead?.generation == current, shellRead?.result == nil { readTask = task } else { task.cancel() }
                    }
                }
            }
        } onCancel: {
            // The read stays registered: data it still returns goes to the next caller.
            cancelRead(forget: false)
            wake()
        }
        if Task.isCancelled {
            if case .data(let data) = outcome { lock.withLock { injected.insert(data, at: 0) } }
            throw CancellationError()
        }
        return outcome
    }

    /// Nil when the read was cancelled without data: the shell has not ended.
    private static func readOnce(_ shell: any SSHShell) async -> Outcome? {
        do {
            guard let data = try await shell.read() else { return .ended }
            return .data(data)
        } catch {
            return Task.isCancelled ? nil : .ended
        }
    }

    private func finishRead(_ result: Outcome?, generation current: Int) {
        let continuation: CheckedContinuation<Outcome, Never>? = lock.withLock {
            guard let pending = shellRead, pending.generation == current, pending.result == nil else { return nil }
            readTask = nil
            guard let result else {
                // A cancelled read: a caller still waiting starts a new one.
                shellRead = nil
                defer { interrupt = nil }
                return interrupt
            }
            guard let waiting = interrupt else {
                shellRead = (current, result)
                return nil
            }
            interrupt = nil
            shellRead = nil
            return waiting
        }
        continuation?.resume(returning: result ?? .interrupted)
    }

    /// Cancels the shell read in flight. With `forget`, a result it still returns is dropped.
    private func cancelRead(forget: Bool = true) {
        let task = lock.withLock {
            defer {
                readTask = nil
                if forget, shellRead?.result == nil { shellRead = nil }
            }
            return readTask
        }
        task?.cancel()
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
        racing?.resume(returning: .interrupted)
    }

    public func write(_ data: Data) async throws {
        let target: (any SSHShell)? = lock.withLock {
            if shell != nil { inputGeneration = generation }
            return shell
        }
        guard let target else { return }
        try await target.write(data)
    }

    /// True when anything was written to the shell of `generation`: keys, a paste or a reply
    /// of the terminal. Text the session sends on its own, such as the startup command, is not.
    func receivedInput(in generation: Int) -> Bool {
        lock.withLock { inputGeneration == generation }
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
        cancelRead()
        let (shell, notify) = lock.withLock {
            defer {
                closed = true
                self.shell = nil
                shellRead = nil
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
        cancelRead()
        let (current, previous) = lock.withLock {
            let previous = self.shell
            generation += 1
            shellRead = nil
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
        cancelRead()
        let shell = lock.withLock {
            let shell = self.shell
            self.shell = nil
            generation += 1
            shellRead = nil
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
