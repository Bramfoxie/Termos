import Foundation
import Testing
@testable import TermosTerminal
@testable import TermosTerminalSupport

struct Deadline: Error {}

func beforeDeadline<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await Task.sleep(for: .seconds(10))
            throw Deadline()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

func until(_ condition: @escaping @Sendable () async -> Bool) async throws {
    try await beforeDeadline {
        while !(await condition()) {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}

private func collect(_ io: LocalProcessIO, minimum: Int = .max) async throws -> Data {
    try await beforeDeadline {
        var output = Data()
        while output.count < minimum, let chunk = try await io.read() {
            #expect(chunk.count <= terminalChunkLimit)
            output.append(chunk)
        }
        return output
    }
}

struct LocalProcessIOTests {
    @Test func concurrentLaunch() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<16 {
                group.addTask {
                    let marker = "pty-\(index)"
                    let io = try LocalProcessIO(executable: "/bin/sh", args: [
                        "-c", """
                        for file in /dev/fd/*; do
                            fd=${file##*/}
                            if [ "$fd" -gt 2 ] && [ -t "$fd" ]; then exit 1; fi
                        done
                        test -t 0 && test -t 1 && test -t 2 && printf %s "$1"
                        """, "test", marker
                    ])
                    defer { io.close() }
                    let bytes = try await collect(io)
                    #expect(bytes == Data(marker.utf8))
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func reapBeforePull() async throws {
        let io = try LocalProcessIO(executable: "/bin/echo", args: ["last"])
        try await until { !io.isRunning }
        #expect(io.exitCode == 0)
        #expect(io.channel.queue.sync { io.channel.pid } == -1)
        let result = try await collect(io)
        #expect(Array(result) == Array("last\r\n".utf8))
        io.channel.queue.sync {
            io.channel.signal = { _, _ in Issue.record("Signalled a reaped PID"); return 0 }
        }
        io.close()
    }

    @Test func reapBetweenReadAndDelivery() async throws {
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c",
            "stty -echo; printf R; read line; printf tail"])
        defer { io.close() }
        #expect(try await collect(io, minimum: 1) == Data([82]))
        let channel = io.channel
        channel.queue.sync {
            channel.readBytes = { [unowned channel] fd, address, capacity in
                let count = Darwin.read(fd, address, capacity)
                if count > 0 {
                    let deadline = ContinuousClock.now + .seconds(2)
                    while channel.pid > 0 && ContinuousClock.now < deadline { channel.reap() }
                    #expect(channel.pid == -1)
                }
                return count
            }
        }
        let reader = Task { try await collect(io) }
        defer { reader.cancel() }
        try await until { channel.queue.sync { channel.parked } }
        try await io.write(Data("go\n".utf8))
        #expect(try await reader.value == Data("tail".utf8))
    }

    @Test func fullStageAtExit() async throws {
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c",
            "exec /bin/dd if=/dev/zero bs=65537 count=1 2>/dev/null"])
        defer { io.close() }
        try await until { io.channel.queue.sync { io.channel.stagedBytes == terminalChunkLimit } }
        let first = try await beforeDeadline { try await io.read() }
        #expect(first?.count == terminalChunkLimit)
        try await until { !io.isRunning }
        let output = try await collect(io)
        #expect(output == Data([0]))
    }

    @Test func eofBeforeExit() async throws {
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c", "exec /bin/sleep 30 </dev/null >/dev/null 2>&1"])
        defer { io.close() }
        io.channel.queue.sync { io.channel.endOutput() }
        #expect(try await collect(io).isEmpty)
        #expect(io.isRunning)
    }

    @Test func floodWithoutDemand() async throws {
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c", "exec /bin/dd if=/dev/zero bs=65536 count=256 2>/dev/null"])
        defer { io.close() }
        let channel = io.channel
        #expect(channel.queue.sync { fcntl(channel.fd, F_GETFD) & FD_CLOEXEC != 0 })
        try await until {
            channel.queue.sync { channel.stagedBytes == terminalChunkLimit }
        }
        #expect(io.isRunning)
        #expect(try await collect(io) == Data(repeating: 0, count: 16 << 20))
    }

    @Test func readFailure() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat")
        defer { io.close() }
        let channel = io.channel
        channel.queue.sync {
            channel.readBytes = { _, _, _ in
                errno = EINVAL
                return -1
            }
        }
        do {
            _ = try await beforeDeadline { try await io.read() }
            Issue.record("Expected a read failure")
        } catch TerminalIOError.transport(let message) {
            #expect(message.contains("read"))
            #expect(message.contains("(\(EINVAL))"))
        }
    }

    @Test func exclusiveReader() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat")
        defer { io.close() }
        let reader = Task { try await io.read() }
        try await until { io.channel.queue.sync { io.channel.parked } }
        await #expect(throws: TerminalIOError.concurrentRead) { try await io.read() }
        let overlap = Task { try await io.read() }
        overlap.cancel()
        await #expect(throws: TerminalIOError.concurrentRead) { try await overlap.value }
        #expect(io.channel.queue.sync { io.channel.parked })
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await reader.value }
        try await io.write(Data("after-pause\n".utf8))
        let marker = Data("after-pause\r\n".utf8)
        #expect(try await collect(io, minimum: marker.count).starts(with: marker))
    }

    @Test func blockedWrite() async throws {
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c",
            "stty raw -echo; printf R; kill -STOP $$; exec /bin/cat"])
        defer { io.close() }
        #expect(try await collect(io, minimum: 1) == Data([82]))
        let channel = io.channel
        try await until {
            channel.queue.sync {
                var status: Int32 = 0
                return channel.pid > 0 && waitpid(channel.pid, &status, WUNTRACED | WNOHANG) > 0 && status & 255 == 127
            }
        }
        let blob = Data((0..<(1 << 18)).map { UInt8(truncatingIfNeeded: $0) })
        let first = Task { try await io.write(blob) }
        defer { first.cancel() }
        try await until { channel.queue.sync { channel.blockedWrites > 0 } }
        let queued = channel.queue.sync { channel.pending }
        #expect(queued.count < terminalChunkLimit && !queued.isEmpty)
        #expect(queued == blob.prefix(terminalChunkLimit).suffix(queued.count))
        let marker = Data("next".utf8)
        let second = Task { try await io.write(marker) }
        defer { second.cancel() }
        channel.queue.sync { if channel.pid > 0 { kill(channel.pid, SIGCONT) } }
        #expect(try await collect(io, minimum: blob.count + marker.count) == blob + marker)
        try await first.value
        try await second.value
    }

    @Test func releaseBlockedWriter() async throws {
        var io: LocalProcessIO? = try LocalProcessIO(executable: "/bin/sh", args: ["-c", "stty raw -echo; printf R; exec /bin/sleep 30"])
        _ = try await collect(io!, minimum: 1)
        weak let owner = io
        let channel = io!.channel
        let writer = Task { try await channel.write(Data(count: 1 << 20)) }
        defer { writer.cancel() }
        try await until { channel.queue.sync { channel.blockedWrites > 0 } }
        io = nil
        #expect(owner == nil)
        await #expect(throws: TerminalIOError.closed) { try await writer.value }
        try await until { channel.queue.sync { channel.pid == -1 } }
    }
}
