import Darwin
import Foundation
import SwiftTerm
import TermosTerminal
import TermosTerminalPTY

/// Failures from launching the local process.
public enum LocalProcessError: Error, Sendable {
    case spawnFailed(errno: Int32)
}

/// A `TerminalIO` that runs a local command under a PTY.
///
/// Used for tests, previews and benchmarks. Production SSH sessions adapt
/// their shell to `TerminalIO` instead.
///
/// The master stages up to 64 KiB before suspending reads.
/// Pending input occupies at most one 64 KiB chunk. Both directions share one FD.
public final class LocalProcessIO: TerminalIO {
    private static let launchLock = NSLock()
    let channel: PTYChannel
    public var exitCode: Int32? { channel.queue.sync { channel.exitCode } }
    public var isRunning: Bool { channel.queue.sync { channel.pid > 0 } }

    public init(
        executable: String = "/bin/bash",
        args: [String] = [],
        environment: [String]? = nil,
        currentDirectory: String? = nil,
        cols: Int = 80,
        rows: Int = 24
    ) throws {
        let env = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
        var master: Int32 = -1
        var pid: pid_t = -1
        let rc = Self.launchLock.withLock {
            withCStrings([executable] + args) { argv in
                withCStrings(env) { envp in
                    withCStringOrNil(currentDirectory) { cwd in
                        tterm_pty_spawn(executable, argv, envp, cwd, Int32(rows), Int32(cols), &master, &pid)
                    }
                }
            }
        }
        guard rc == 0 else {
            throw LocalProcessError.spawnFailed(errno: rc)
        }
        channel = PTYChannel(fd: master, pid: pid)
        channel.start()
    }

    deinit { close() }

    public func read() async throws -> Data? {
        try await channel.next()
    }

    public func write(_ data: Data) async throws {
        try await channel.write(data)
    }

    public func resize(cols: Int, rows: Int) {
        channel.queue.sync {
            if !channel.closed {
                _ = tterm_pty_set_size(channel.fd, Int32(clamping: rows), Int32(clamping: cols))
            }
        }
    }

    public func close() {
        channel.queue.sync { channel.close() }
    }
}

/// Only queue touches mutable state, including waitpid and kill. The process
/// source owns the channel until reap, even if the session goes away first.
final class PTYChannel: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.termos.pty", qos: .userInitiated)
    let fd: Int32
    private(set) var pid: pid_t
    private(set) var exitCode: Int32?
    private(set) var closed = false
    private let process: DispatchSourceTimer
    private let reads: DispatchSourceRead
    private let writes: DispatchSourceWrite
    var signal: (pid_t, Int32) -> Int32 = Darwin.kill
    var readBytes: (Int32, UnsafeMutableRawPointer, Int) -> Int = Darwin.read
    private var reader: CheckedContinuation<Data?, Error>?
    private var staged = Data()
    var stagedBytes: Int { staged.count }
    private var readID: UInt64 = 0
    private var reading = false
    private var eof = false
    private var failure: TerminalIOError?
    private(set) var pending = Data()
    private(set) var blockedWrites = 0
    private(set) var peakPending = 0
    private var writer: UUID?
    private var waitingWriters: [(UUID, CheckedContinuation<Void, Error>)] = []
    private var writeCompletion: CheckedContinuation<Void, Error>?
    var parked: Bool { reader != nil }

    init(fd: Int32, pid: pid_t) {
        self.fd = fd
        self.pid = pid
        process = DispatchSource.makeTimerSource(queue: queue)
        reads = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        writes = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
    }

    func start() {
        process.setEventHandler { self.reap() }
        reads.setEventHandler { [weak self] in self?.pull() }
        writes.setEventHandler { [weak self] in self?.flush() }
        let group = DispatchGroup()
        group.enter()
        group.enter()
        reads.setCancelHandler { group.leave() }
        writes.setCancelHandler { group.leave() }
        group.notify(queue: queue) { [fd] in Darwin.close(fd) }
        process.schedule(deadline: .now(), repeating: .milliseconds(25))
        reads.activate()
        process.activate()
        queue.sync { reap() }
    }

    func reap() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard pid > 0 else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, WNOHANG) } while result < 0 && errno == EINTR
        guard result != 0 else { return }
        if result == pid, status & 127 == 0 { exitCode = (status >> 8) & 255 }
        pid = -1
        process.cancel()
    }

    func next() async throws -> Data? {
        let id: UInt64? = queue.sync {
            guard !reading else { return nil }
            reading = true
            readID &+= 1
            return readID
        }
        guard let id else { throw TerminalIOError.concurrentRead }
        defer { queue.sync { reading = false } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.sync {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if let failure, staged.isEmpty {
                        continuation.resume(throwing: failure)
                    } else if !staged.isEmpty {
                        if staged.count == terminalChunkLimit && failure == nil && !eof { reads.resume() }
                        continuation.resume(returning: staged)
                        staged = Data()
                    } else if closed || eof {
                        continuation.resume(returning: nil)
                    } else {
                        reader = continuation
                        pull()
                    }
                }
            }
        } onCancel: {
            self.queue.sync {
                if self.readID == id { self.complete(.failure(CancellationError())) }
            }
        }
    }

    private func complete(_ result: Result<Data?, Error>) {
        guard let reader else { return }
        self.reader = nil
        reader.resume(with: result)
    }

    private func pull() {
        guard !closed, staged.count < terminalChunkLimit, !eof, failure == nil else { return }
        var data = Data(count: terminalChunkLimit - staged.count)
        var count = 0
        var terminalRead: Int32?
        data.withUnsafeMutableBytes { buffer in
            while count < buffer.count {
                let n = readBytes(fd, buffer.baseAddress! + count, buffer.count - count)
                if n > 0 {
                    count += n
                } else if n == 0 || errno != EINTR {
                    terminalRead = n == 0 ? 0 : errno
                    break
                }
            }
        }
        if count > 0 {
            data.count = count
            if reader != nil {
                complete(.success(data))
            } else {
                staged.append(data)
                if staged.count == terminalChunkLimit { reads.suspend() }
            }
        }
        if terminalRead == 0 {
            endOutput()
        } else if let terminalRead, terminalRead != EAGAIN {
            fail("read", terminalRead)
        }
    }

    func endOutput() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, !eof, failure == nil else { return }
        if staged.count < terminalChunkLimit { reads.suspend() }
        eof = true
        complete(.success(nil))
    }

    private func fail(_ operation: String, _ code: Int32) {
        let error = TerminalIOError.transport("\(operation): \(String(cString: strerror(code))) (\(code))")
        if !eof && staged.count < terminalChunkLimit && failure == nil { reads.suspend() }
        failure = error
        complete(.failure(error))
        completeWrite(.failure(error))
    }

    func write(_ data: Data) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await claimWriter(id)
            defer { queue.sync { releaseWriter() } }
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = offset + min(terminalChunkLimit, data.endIndex - offset)
                try await writeChunk(data[offset..<end])
                offset = end
            }
        } onCancel: {
            self.queue.sync {
                if let index = self.waitingWriters.firstIndex(where: { $0.0 == id }) {
                    self.waitingWriters.remove(at: index).1.resume(throwing: CancellationError())
                } else if self.writer == id {
                    self.completeWrite(.failure(CancellationError()))
                }
            }
        }
    }

    private func claimWriter(_ id: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.sync {
                if let error = outputError() {
                    continuation.resume(throwing: error)
                } else if writer == nil {
                    writer = id
                    continuation.resume()
                } else {
                    waitingWriters.append((id, continuation))
                }
            }
        }
    }

    private func releaseWriter() {
        guard !waitingWriters.isEmpty else {
            writer = nil
            return
        }
        let (id, continuation) = waitingWriters.removeFirst()
        writer = id
        continuation.resume()
    }

    private func outputError() -> (any Error)? {
        if Task.isCancelled { return CancellationError() }
        if closed { return TerminalIOError.closed }
        return failure
    }

    private func writeChunk(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.sync {
                if let error = outputError() {
                    continuation.resume(throwing: error)
                    return
                }
                pending = data
                peakPending = max(peakPending, pending.count)
                writeCompletion = continuation
                writes.resume()
                flush()
            }
        }
    }

    private func completeWrite(_ result: Result<Void, Error>) {
        guard let completion = writeCompletion else { return }
        writeCompletion = nil
        pending = Data()
        writes.suspend()
        completion.resume(with: result)
    }

    private func flush() {
        guard !pending.isEmpty else { return }
        while !pending.isEmpty {
            let n = pending.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            if n > 0 {
                pending.removeFirst(n)
            } else if n < 0 && errno == EAGAIN {
                blockedWrites += 1
                return
            } else if n == 0 || errno != EINTR {
                fail("write", n == 0 ? EIO : errno)
                return
            }
        }
        completeWrite(.success(()))
    }

    func close() {
        guard !closed else { return }
        closed = true
        complete(.success(nil))
        if staged.count == terminalChunkLimit || eof || failure != nil { reads.resume() }
        staged = Data()
        reads.cancel()
        completeWrite(.failure(TerminalIOError.closed))
        let waiting = waitingWriters
        waitingWriters.removeAll()
        for (_, continuation) in waiting { continuation.resume(throwing: TerminalIOError.closed) }
        writes.resume()
        writes.cancel()
        reap()
        if pid > 0 { _ = signal(pid, SIGKILL) }
    }
}

private func withCStrings<R>(_ values: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
    var owned: [UnsafeMutablePointer<CChar>?] = values.map { $0.withCString { strdup($0) } }
    owned.append(nil)
    defer { owned.compactMap { $0 }.forEach { free($0) } }
    return body(owned)
}

private func withCStringOrNil<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let value else { return body(nil) }
    return value.withCString { body($0) }
}
