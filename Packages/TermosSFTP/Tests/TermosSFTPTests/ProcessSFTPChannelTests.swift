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
            await Task.yield()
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

    @Test func cancellingAReadLeavesTheChannelUsable() async throws {
        let channel = try ProcessSFTPChannel(executableURL: URL(fileURLWithPath: "/bin/cat"))
        let reading = Task { try await channel.read() }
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
}
