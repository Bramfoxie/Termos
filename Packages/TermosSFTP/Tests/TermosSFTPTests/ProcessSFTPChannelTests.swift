import Foundation
import Testing

@testable import TermosSFTP

@Suite(.timeLimit(.minutes(1))) struct ProcessSFTPChannelTests {
    private func shell(_ script: String, grace: Duration = .milliseconds(200)) throws -> ProcessSFTPChannel {
        try ProcessSFTPChannel(
            executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
            terminationGrace: grace
        )
    }

    private func isGone(_ pid: Int32) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    private func waitUntilGone(_ pid: Int32) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if isGone(pid) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return isGone(pid)
    }

    @Test func closeKillsAChildThatIgnoresTerminate() async throws {
        let channel = try shell("trap '' TERM; echo ready; while :; do sleep 1; done")
        let first = try await channel.read()
        #expect(first == Data("ready\n".utf8))
        let start = ContinuousClock.now
        await channel.close()
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(isGone(channel.processIdentifier))
        #expect(channel.exitStatus == 128 + SIGKILL)
        #expect(channel.openDescriptors.current == 0)
    }

    @Test func closeEndsAWriteBlockedOnAChildThatNeverReads() async throws {
        let channel = try ProcessSFTPChannel(
            executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"],
            terminationGrace: .milliseconds(200)
        )
        let payload = Data(count: 8 * 1024 * 1024)
        let writing = Task {
            do {
                try await channel.write(payload)
                return "completed"
            } catch {
                return "\(error)"
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await channel.pendingWriteCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(await channel.pendingWriteCount == 1)
        await channel.close()
        #expect(await writing.value == "\(SFTPError.closed)")
        #expect(isGone(channel.processIdentifier))
    }

    @Test func droppingTheChannelEndsTheChildAndClosesDescriptors() async throws {
        var probe: DescriptorCount?
        var pid: Int32 = 0
        do {
            let channel = try ProcessSFTPChannel(
                executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"],
                terminationGrace: .milliseconds(200)
            )
            probe = channel.openDescriptors
            pid = channel.processIdentifier
            #expect(probe?.current == 3)
        }
        #expect(await waitUntilGone(pid))
        let deadline = ContinuousClock.now + .seconds(10)
        while (probe?.current ?? 0) > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(probe?.current == 0)
    }

    @Test func writingToAChildThatExitedFailsWithoutSIGPIPE() async throws {
        let channel = try shell("exit 0")
        #expect(try await channel.read() == nil)
        await expectError(.connectionLost) { try await channel.write(Data(count: 1_000_000)) }
        await channel.close()
    }

    @Test func standardErrorAndExitStatusAreKept() async throws {
        let channel = try shell("echo oops >&2; exit 3")
        #expect(try await channel.read() == nil)
        await channel.close()
        #expect(channel.exitStatus == 3)
        #expect(channel.standardErrorTail == "oops\n")
    }

    @Test func standardErrorKeepsOnlyTheTail() async throws {
        let channel = try shell("head -c 100000 /dev/zero | tr '\\0' a >&2; echo end >&2")
        #expect(try await channel.read() == nil)
        await channel.close()
        let tail = channel.standardErrorTail
        #expect(tail.count <= 8 * 1024)
        #expect(tail.hasSuffix("aend\n"))
    }

    private func waitForPendingRead(_ channel: ProcessSFTPChannel) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await channel.hasPendingRead) {
            guard ContinuousClock.now < deadline else {
                Issue.record("the read never became pending")
                return
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func cancellingAReadLeavesTheChannelUsable() async throws {
        let channel = try ProcessSFTPChannel(executableURL: URL(fileURLWithPath: "/bin/cat"))
        let reading = Task { try await channel.read() }
        await waitForPendingRead(channel)
        reading.cancel()
        await expectCancellation { _ = try await reading.value }
        try await channel.write(Data("hi".utf8))
        #expect(try await channel.read() == Data("hi".utf8))
        await channel.close()
    }

    @Test func readAndWriteAfterCloseEnd() async throws {
        let channel = try ProcessSFTPChannel(executableURL: URL(fileURLWithPath: "/bin/cat"))
        await channel.close()
        #expect(try await channel.read() == nil)
        await expectError(.closed) { try await channel.write(Data("x".utf8)) }
        await channel.close()
    }

    @Test func closeEndsAPendingRead() async throws {
        let channel = try ProcessSFTPChannel(executableURL: URL(fileURLWithPath: "/bin/cat"))
        let reading = Task { try await channel.read() }
        await waitForPendingRead(channel)
        await channel.close()
        #expect(try await reading.value == nil)
    }

    @Test func aMissingExecutableFailsToStart() throws {
        do {
            _ = try ProcessSFTPChannel(executableURL: URL(fileURLWithPath: "/nonexistent/sftp"))
            Issue.record("Expected failure")
        } catch let error as SFTPError {
            #expect(error == .localFailure(path: "/nonexistent/sftp", code: ENOENT))
        }
    }

    @Test func cancellingStartAgainstASilentChildEndsIt() async throws {
        let channel = try ProcessSFTPChannel(
            executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["60"],
            terminationGrace: .milliseconds(200)
        )
        let client = SFTPClient(channel: channel)
        let starting = Task { try await client.start() }
        starting.cancel()
        await expectCancellation { try await starting.value }
        await client.close()
        await channel.close()
        #expect(isGone(channel.processIdentifier))
    }

    @Test func manyChannelsDoNotLeakDescriptors() async throws {
        var probes: [DescriptorCount] = []
        for _ in 0..<100 {
            let channel = try shell("exit 0")
            probes.append(channel.openDescriptors)
            _ = try await channel.read()
            await channel.close()
        }
        #expect(probes.allSatisfy { $0.current == 0 })
    }

    private func startedPID(_ channel: ProcessSFTPChannel) async throws -> Int32 {
        let data = try #require(try await channel.read())
        return try #require(Int32(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func waitForExit(_ channel: ProcessSFTPChannel) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while channel.exitStatus == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func closeKillsADescendantThatOutlivedTheChild() async throws {
        let channel = try shell("(sleep 300 >/dev/null 2>&1 </dev/null & echo $!); exit 0")
        let descendant = try await startedPID(channel)
        defer { kill(descendant, SIGKILL) }
        await waitForExit(channel)
        #expect(channel.exitStatus == 0)
        await channel.close()
        #expect(isGone(descendant))
    }

    @Test func closeKillsADescendantThatIgnoresTerminateAfterTheChildDied() async throws {
        let channel = try shell("(trap '' TERM; exec sleep 300) >/dev/null 2>&1 </dev/null & echo $!; wait")
        let descendant = try await startedPID(channel)
        defer { kill(descendant, SIGKILL) }
        let start = ContinuousClock.now
        await channel.close()
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(isGone(descendant))
        #expect(isGone(channel.processIdentifier))
    }

    @Test func droppingTheChannelKillsTheDescendantsToo() async throws {
        var descendant: Int32 = 0
        do {
            let channel = try shell("(trap '' TERM; exec sleep 300) >/dev/null 2>&1 </dev/null & echo $!; wait")
            descendant = try await startedPID(channel)
        }
        defer { kill(descendant, SIGKILL) }
        #expect(await waitUntilGone(descendant))
    }

    @Test func theFinalDrainTakesEverythingTheChildLeftOnStandardError() async throws {
        let engine = try ProcessEngine(
            path: "/bin/sh", arguments: ["-c", "head -c 60000 /dev/zero | tr '\\0' a >&2; echo end >&2"],
            environment: nil, directory: nil, grace: .milliseconds(200)
        )
        let source = engine.queue.sync { () -> (any DispatchSourceRead)? in
            engine.errorSource?.suspend()
            return engine.errorSource
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while engine.exitStatus == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        engine.queue.sync { engine.drainErrors() }
        source?.resume()
        #expect(engine.standardErrorTail.hasSuffix("aend\n"))
        #expect(engine.standardErrorTail.utf8.count == 8 * 1024)
        await engine.shutDown()
    }

    @Test func standardOutputIsReadOnlyWhileAReaderWaits() async throws {
        let engine = try ProcessEngine(
            path: "/bin/cat", arguments: [], environment: nil, directory: nil, grace: .milliseconds(200)
        )
        try await engine.write(Data("abc".utf8))
        var descriptor = pollfd(fd: engine.outputFD, events: Int16(POLLIN), revents: 0)
        #expect(poll(&descriptor, 1, 10_000) == 1)
        engine.queue.sync { engine.outputReady() }
        #expect(try await engine.read() == Data("abc".utf8))
        await engine.shutDown()
    }

    @Test func closeReturnsOnlyAfterEveryDescriptorIsClosed() async throws {
        for _ in 0..<40 {
            let channel = try shell("exit 0")
            _ = try await channel.read()
            await channel.close()
            #expect(channel.openDescriptors.current == 0)
        }
    }

    /// True while the descriptor is still the same pipe. A closed number
    /// that another thread reused is a different pipe.
    private func isStillOpen(_ fd: Int32, as identity: UInt64) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && UInt64(info.st_ino) == identity
    }

    private func identity(_ fd: Int32) -> UInt64 {
        var info = stat()
        fstat(fd, &info)
        return UInt64(info.st_ino)
    }

    @Test func aFailedPipeSetupLeavesNoDescriptorOpen() throws {
        var raw: [(Int32, UInt64)] = []
        #expect(throws: SFTPError.localFailure(path: "p", code: EMFILE)) {
            _ = try ProcessEngine.makePipe(
                "p", move: { _ in
                    errno = EMFILE
                    return -1
                }, observe: { raw = [($0, identity($0)), ($1, identity($1))] }
            )
        }
        #expect(raw.count == 2)
        for (fd, id) in raw {
            #expect(!isStillOpen(fd, as: id))
        }
        var moved: [(Int32, UInt64)] = []
        var calls = 0
        #expect(throws: SFTPError.localFailure(path: "p", code: EMFILE)) {
            _ = try ProcessEngine.makePipe(
                "p", move: { fd in
                    calls += 1
                    if calls == 2 {
                        errno = EMFILE
                        return -1
                    }
                    let copy = fcntl(fd, F_DUPFD_CLOEXEC, 3)
                    moved.append((copy, identity(copy)))
                    return copy
                }
            )
        }
        #expect(moved.count == 1)
        for (fd, id) in moved {
            #expect(!isStillOpen(fd, as: id))
        }
    }
}
