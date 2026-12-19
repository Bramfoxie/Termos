import Darwin
import Foundation
import TermosSFTP
import TermosSSH
import Testing
@testable import TermosSession

/// A scratch directory under the workspace temp area, removed by `remove()`.
struct Scratch {
    let url: URL

    init() throws {
        let root = ProcessInfo.processInfo.environment["TERMOS_TEST_TMP"].map { URL(fileURLWithPath: $0) }
            ?? DockerEnvironment.packageRoot.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".agents/temp/session-tests")
        url = root.appendingPathComponent("transfer-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String, _ data: Data) throws -> URL {
        let target = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target)
        return target
    }

    func names(_ relative: String = "") -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent(relative).path).sorted()) ?? []
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

func pattern(_ count: Int, seed: UInt8 = 7) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

@MainActor
@Suite("Transfers", .serialized, .timeLimit(.minutes(1)))
struct TransferTests {
    static let fast = ReconnectPolicy(base: .milliseconds(10), cap: .milliseconds(50), maxAttempts: 5, stablePeriod: .seconds(60), jitter: 0)

    struct Rig {
        let engine: SessionEngine
        let transport: FakeTransport
        let server: FakeSFTPServer
        let scratch: Scratch
        @MainActor var transfers: TransferEngine { engine.transfers }
    }

    func rig(policy: ReconnectPolicy = TransferTests.fast) throws -> Rig {
        let transport = FakeTransport()
        let server = FakeSFTPServer()
        transport.sftp.set(server)
        let engine = SessionEngine(
            transport: transport, resolver: Fixture.resolver(), clock: TestClock(), transferPolicy: policy)
        return Rig(engine: engine, transport: transport, server: server, scratch: try Scratch())
    }

    func finish(_ rig: Rig) async {
        await rig.engine.shutdown(deadline: .seconds(2))
        rig.scratch.remove()
    }

    func withRig(_ body: (Rig) async throws -> Void) async throws {
        let rig = try rig()
        do {
            try await body(rig)
        } catch {
            await finish(rig)
            throw error
        }
        await finish(rig)
    }

    static let target = ConnectTarget.host(Fixture.hostID)

    /// Waits up to `timeout` for `condition`.
    func wait(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    func settled(_ item: TransferItem) async -> TransferState {
        _ = await wait { item.state.isSettled }
        return item.state
    }

    static func isFinished(_ state: TransferState) -> Bool {
        if case .finished = state { return true }
        return false
    }

    /// Names a TermosSFTP staging file uses.
    static func isStaging(_ name: String) -> Bool {
        name.hasSuffix(".sftp-resume") || name.hasSuffix(".sftp-resume.meta") || name.hasSuffix(".sftp-part")
    }

    @Test func openSFTPStartsAClientOnTheSubsystem() async throws {
        let connection = FakeConnection(endpoint: Fixture.hop.endpoint, busyPorts: [], sftp: FakeSFTPServer())
        let client = try await connection.openSFTP(configuration: SFTPClientConfiguration(stallTimeout: .seconds(30)))
        #expect(try await client.realpath(".").string == "/home/tester")
        await client.close()

        let refused = FakeConnection(endpoint: Fixture.hop.endpoint, busyPorts: [])
        await #expect(throws: SSHError.sessionFailed) {
            _ = try await refused.openSFTP()
        }
    }

    @Test func pausedTransferDoesNotResumeOnAnEditedRoute() async throws {
        let transport = FakeTransport()
        let server = FakeSFTPServer()
        transport.sftp.set(server)
        let resolver = MutableResolver([Self.target: Fixture.route])
        let engine = SessionEngine(transport: transport, resolver: resolver, clock: TestClock(), transferPolicy: Self.fast)
        let rig = Rig(engine: engine, transport: transport, server: server, scratch: try Scratch())
        defer { rig.scratch.remove() }
        let source = try rig.scratch.file("report.pdf", pattern(1000))
        let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
        rig.transfers.pause(item.id)
        try #require(await wait { item.state == .paused })
        try await Task.sleep(for: .milliseconds(50))
        var moved = Fixture.hop
        moved.endpoint = SSHEndpoint(host: "10.0.9.9", port: 22, username: "deploy")
        resolver.routes.set([Self.target: ConnectionRoute(hops: [moved])])

        rig.transfers.resume(item.id)

        #expect(await settled(item) == .failed(.routeChanged))
        #expect(!transport.connections.get().contains { $0.endpoint == moved.endpoint })
        #expect(server.data("/home/tester/report.pdf") == nil)
        await engine.shutdown(deadline: .seconds(2))
    }

    @Test func fileBrowserClosedWhileOpeningKeepsNoConnection() async throws {
        let transport = FakeTransport()
        transport.sftp.set(FakeSFTPServer())
        let resolver = MutableResolver([Self.target: Fixture.route])
        let engine = SessionEngine(transport: transport, resolver: resolver, clock: TestClock(), transferPolicy: Self.fast)
        let terminal = engine.open(Self.target)
        try #require(await wait { terminal.state == .connected })
        let entered = Locked(false)
        let released = Locked(false)
        let gate = Task { while !released.get() { try? await Task.sleep(for: .milliseconds(5)) } }
        resolver.beforeRoute.set {
            entered.set(true)
            await gate.value
        }
        let browser = engine.transfers.fileSession(for: Self.target)
        let opening = Task { await browser.connect() }
        try #require(await wait { entered.get() })

        browser.close()
        released.set(true)
        await opening.value
        engine.close(terminal)

        #expect(await wait { transport.last?.closed.get() == true })
        #expect(transport.last?.subsystems.get().isEmpty == true)
        #expect(browser.state == .idle)
        await engine.shutdown(deadline: .seconds(2))
    }

    @Test func uploadsAFile() async throws {
        try await withRig { rig in
            let data = pattern(300_000)
            let source = try rig.scratch.file("report.pdf", data)
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            let state = await settled(item)
            #expect(Self.isFinished(state), "\(state)")
            #expect(rig.server.data("/home/tester/report.pdf") == data)
            #expect(rig.server.children(of: "/home/tester") == ["report.pdf"])
            #expect(item.progress.completedBytes == UInt64(data.count))
            #expect(item.progress.fraction == 1)
        }
    }

    @Test func downloadsAFile() async throws {
        try await withRig { rig in
            let data = pattern(200_000, seed: 3)
            rig.server.setFile("/home/tester/db.sql.gz", data)
            let item = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/db.sql.gz", isDirectory: false, size: UInt64(data.count))],
                from: Self.target, to: rig.scratch.url).first)
            let state = await settled(item)
            #expect(Self.isFinished(state), "\(state)")
            let received = try Data(contentsOf: rig.scratch.url.appendingPathComponent("db.sql.gz"))
            #expect(received == data)
            #expect(rig.scratch.names() == ["db.sql.gz"])
            #expect(item.revealURL.lastPathComponent == "db.sql.gz")
        }
    }

    @Test func downloadsToANamedFile() async throws {
        try await withRig { rig in
            rig.server.setFile("/home/tester/a.txt", Data("hello".utf8))
            let item = rig.transfers.download(
                RemoteSource(path: "/home/tester/a.txt", isDirectory: false), from: Self.target,
                toFile: rig.scratch.url.appendingPathComponent("sub/b.txt"))
            #expect(Self.isFinished(await settled(item)))
            let text = try String(contentsOf: rig.scratch.url.appendingPathComponent("sub/b.txt"), encoding: .utf8)
            #expect(text == "hello")
        }
    }

    @Test func uploadsAndDownloadsATree() async throws {
        try await withRig { rig in
            _ = try rig.scratch.file("site/index.html", Data("<h1>".utf8))
            _ = try rig.scratch.file("site/.env", Data("A=1".utf8))
            _ = try rig.scratch.file("site/assets/app.js", pattern(70_000))
            _ = try rig.scratch.file("site/assets/deep/x/y.bin", pattern(10))
            try FileManager.default.createDirectory(at: rig.scratch.url.appendingPathComponent("site/empty"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                atPath: rig.scratch.url.appendingPathComponent("site/current").path, withDestinationPath: "assets")
            let item = try #require(rig.transfers.upload([rig.scratch.url.appendingPathComponent("site")], to: "/home/tester", on: Self.target).first)
            #expect(item.isDirectory)
            let state = await settled(item)
            #expect(Self.isFinished(state), "\(state)")
            #expect(rig.server.data("/home/tester/site/assets/app.js") == pattern(70_000))
            #expect(rig.server.data("/home/tester/site/.env") == Data("A=1".utf8))
            #expect(rig.server.data("/home/tester/site/assets/deep/x/y.bin") == pattern(10))
            #expect(rig.server.node("/home/tester/site/empty") != nil)
            guard case .symlink(let target)? = rig.server.node("/home/tester/site/current")?.kind else {
                Issue.record("link missing")
                return
            }
            #expect(target == "assets")
            #expect(item.progress.totalFiles == 5)
            #expect(item.progress.completedFiles == 5)
            #expect(item.memory.completedCount == 0)
            #expect(!rig.server.allPaths(under: "/home/tester").contains { Self.isStaging($0) })

            let back = rig.scratch.url.appendingPathComponent("back")
            let download = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/site", isDirectory: true)], from: Self.target, to: back).first)
            #expect(Self.isFinished(await settled(download)))
            let script = try Data(contentsOf: back.appendingPathComponent("site/assets/app.js"))
            #expect(script == pattern(70_000))
            let link = try FileManager.default.destinationOfSymbolicLink(atPath: back.appendingPathComponent("site/current").path)
            #expect(link == "assets")
            #expect(rig.scratch.names("back/site") == [".env", "assets", "current", "empty", "index.html"])
        }
    }

    @Test func entryVanishedDuringUploadedTreeIsRecorded() async throws {
        try await withRig { rig in
            try FileManager.default.createDirectory(
                at: rig.scratch.url.appendingPathComponent("site/adir"), withIntermediateDirectories: true)
            _ = try rig.scratch.file("site/bfile.txt", Data("gone".utf8))
            _ = try rig.scratch.file("site/ok.txt", Data("ok".utf8))
            let gone = rig.scratch.url.appendingPathComponent("site/bfile.txt")
            rig.server.onMakeDirectory = { path in
                if path == "/home/tester/site/adir" { try? FileManager.default.removeItem(at: gone) }
            }
            let item = try #require(rig.transfers.upload([rig.scratch.url.appendingPathComponent("site")], to: "/home/tester", on: Self.target).first)
            let failure = SFTPError.localFailure(path: gone.path, code: ENOENT)
            #expect(await settled(item) == .failed(.entries(failed: 1, first: failure, path: "bfile.txt")))
            #expect(item.failedCount == 1)
            #expect(item.failedEntries == [TransferEntryFailure(path: "bfile.txt", error: failure)])
            #expect(rig.server.data("/home/tester/site/ok.txt") == Data("ok".utf8))
        }
    }

    @Test func directoryVanishedDuringUploadedTreeIsRecordedWithItsErrno() async throws {
        try await withRig { rig in
            _ = try rig.scratch.file("site/adir/inner.txt", Data("x".utf8))
            _ = try rig.scratch.file("site/ok.txt", Data("ok".utf8))
            let gone = rig.scratch.url.appendingPathComponent("site/adir")
            rig.server.onMakeDirectory = { path in
                if path == "/home/tester/site/adir" { try? FileManager.default.removeItem(at: gone) }
            }
            let item = try #require(rig.transfers.upload([rig.scratch.url.appendingPathComponent("site")], to: "/home/tester", on: Self.target).first)
            let failure = SFTPError.localFailure(path: gone.path, code: ENOENT)
            #expect(await settled(item) == .failed(.entries(failed: 1, first: failure, path: "adir")))
            #expect(item.failedCount == 1)
            #expect(item.failedEntries == [TransferEntryFailure(path: "adir", error: failure)])
            #expect(rig.server.data("/home/tester/site/ok.txt") == Data("ok".utf8))
        }
    }

    @Test func runsAtMostTheConcurrencyLimit() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(3)
            rig.transfers.maximumConcurrentTransfers = 2
            let sources = try (0..<5).map { try rig.scratch.file("f\($0).bin", pattern(200_000, seed: UInt8($0))) }
            let items = rig.transfers.upload(sources, to: "/home/tester", on: Self.target)
            var peak = 0
            let done = await wait(.seconds(20)) {
                peak = max(peak, items.filter { $0.state.holdsSlot }.count)
                return items.allSatisfy { $0.state.isSettled }
            }
            #expect(done)
            #expect(peak == 2)
            #expect(items.allSatisfy { Self.isFinished($0.state) })
            for (index, _) in sources.enumerated() {
                #expect(rig.server.data("/home/tester/f\(index).bin") == pattern(200_000, seed: UInt8(index)))
            }
        }
    }

    @Test func asksOnConflictAndOverwrites() async throws {
        try await withRig { rig in
            rig.server.setFile("/home/tester/a.txt", Data("old".utf8))
            let source = try rig.scratch.file("a.txt", Data("new content".utf8))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { if case .conflict = item.state { true } else { false } })
            guard case .conflict(let conflict) = item.state else { return }
            #expect(conflict.name == "a.txt")
            #expect(conflict.existing.size == 3)
            #expect(conflict.incoming.size == 11)
            #expect(conflict.canReplace)
            rig.transfers.resolve(conflict.id, with: .overwrite)
            #expect(Self.isFinished(await settled(item)))
            #expect(rig.server.data("/home/tester/a.txt") == Data("new content".utf8))
        }
    }

    @Test func applyToAllAnswersTheWholeBatch() async throws {
        try await withRig { rig in
            var sources: [URL] = []
            for index in 0..<4 {
                rig.server.setFile("/home/tester/c\(index).txt", Data("old".utf8))
                sources.append(try rig.scratch.file("c\(index).txt", Data("new".utf8)))
            }
            rig.transfers.maximumConcurrentTransfers = 4
            let items = rig.transfers.upload(sources, to: "/home/tester", on: Self.target)
            #expect(await wait { items.contains { if case .conflict = $0.state { true } else { false } } })
            let first = try #require(items.lazy.compactMap { item -> TransferConflict? in
                if case .conflict(let conflict) = item.state { return conflict }
                return nil
            }.first)
            #expect(first.othersInBatch == 3)
            rig.transfers.resolve(first.id, with: .skip, applyToAll: true)
            #expect(await wait { items.allSatisfy { $0.state.isSettled } })
            #expect(items.allSatisfy { Self.isFinished($0.state) })
            for index in 0..<4 { #expect(rig.server.data("/home/tester/c\(index).txt") == Data("old".utf8)) }
        }
    }

    @Test func asksOncePerFileInsideADirectory() async throws {
        try await withRig { rig in
            rig.server.setDirectory("/home/tester/docs")
            rig.server.setFile("/home/tester/docs/a.txt", Data("old a".utf8))
            rig.server.setFile("/home/tester/docs/b.txt", Data("old b".utf8))
            _ = try rig.scratch.file("docs/a.txt", Data("new a".utf8))
            _ = try rig.scratch.file("docs/b.txt", Data("new b".utf8))
            _ = try rig.scratch.file("docs/c.txt", Data("new c".utf8))
            let item = try #require(rig.transfers.upload([rig.scratch.url.appendingPathComponent("docs")], to: "/home/tester", on: Self.target).first)
            var answered: [String] = []
            let done = await wait {
                if case .conflict(let conflict) = item.state {
                    answered.append(conflict.name)
                    rig.transfers.resolve(conflict.id, with: conflict.name == "docs" ? .overwrite : .keepBoth)
                }
                return item.state.isSettled
            }
            #expect(done)
            #expect(Self.isFinished(item.state), "\(item.state)")
            #expect(answered.first == "docs")
            #expect(answered.dropFirst().sorted() == ["a.txt", "b.txt"])
            #expect(rig.server.children(of: "/home/tester/docs") == ["a 2.txt", "a.txt", "b 2.txt", "b.txt", "c.txt"])
            #expect(rig.server.data("/home/tester/docs/a 2.txt") == Data("new a".utf8))
            #expect(rig.server.data("/home/tester/docs/a.txt") == Data("old a".utf8))
        }
    }

    @Test func fixedPoliciesSkipKeepBothAndResume() async throws {
        try await withRig { rig in
            rig.server.setFile("/home/tester/same.bin", pattern(1000))
            rig.server.setFile("/home/tester/other.bin", Data("short".utf8))
            rig.server.setFile("/home/tester/keep.tar.gz", Data("x".utf8))
            let same = try rig.scratch.file("same.bin", pattern(1000, seed: 9))
            let other = try rig.scratch.file("other.bin", pattern(1000))
            let keep = try rig.scratch.file("keep.tar.gz", Data("y".utf8))

            let resumed = rig.transfers.upload([same, other], to: "/home/tester", on: Self.target, policy: .resume)
            #expect(await wait { resumed.allSatisfy { $0.state.isSettled } })
            try #require(resumed.allSatisfy { Self.isFinished($0.state) }, "\(resumed.map(\.state))")
            #expect(rig.server.data("/home/tester/same.bin") == pattern(1000), "same size counts as complete")
            #expect(rig.server.data("/home/tester/other.bin") == pattern(1000), "another size is replaced")
            if case .finished(let outcome) = resumed[0].state { #expect(outcome.skippedFiles == 1) }

            let kept = try #require(rig.transfers.upload([keep], to: "/home/tester", on: Self.target, policy: .keepBoth).first)
            #expect(Self.isFinished(await settled(kept)))
            #expect(kept.destinationName == "keep 2.tar.gz")
            #expect(rig.server.data("/home/tester/keep 2.tar.gz") == Data("y".utf8))

            let skipped = try #require(rig.transfers.upload([keep], to: "/home/tester", on: Self.target, policy: .skip).first)
            #expect(Self.isFinished(await settled(skipped)))
            #expect(rig.server.data("/home/tester/keep.tar.gz") == Data("x".utf8))
        }
    }

    /// Whether the resumed run skips bytes depends on TermosSFTP: it compares the last
    /// megabyte of the partial, which can hold gaps left by writes the pause cancelled.
    @Test func pauseKeepsThePartialAndResumeContinues() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(4)
            let data = pattern(6_000_000)
            let source = try rig.scratch.file("big.bin", data)
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { item.progress.completedBytes > 4_000_000 })
            rig.transfers.pause(item.id)
            #expect(await wait { item.state == .paused })
            let partials = rig.server.children(of: "/home/tester").filter(Self.isStaging)
            #expect(partials.count == 2, "partial and its record: \(partials)")
            #expect(rig.server.data("/home/tester/big.bin") == nil)
            rig.server.dataDelay = nil
            rig.transfers.resume(item.id)
            #expect(Self.isFinished(await settled(item)), "\(item.state)")
            #expect(rig.server.data("/home/tester/big.bin") == data)
            #expect(rig.server.children(of: "/home/tester") == ["big.bin"])
        }
    }

    @Test func aPausedTransferLetsTheAppNap() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(4)
            let source = try rig.scratch.file("big.bin", pattern(3_000_000))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { item.progress.completedBytes > 500_000 })
            #expect(rig.transfers.keepsAppNapAway)
            rig.transfers.pause(item.id)
            #expect(await wait { item.state == .paused })
            #expect(!rig.transfers.keepsAppNapAway)
        }
    }

    @Test func cancelRemovesPartialFiles() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(4)
            let source = try rig.scratch.file("big.bin", pattern(3_000_000))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { item.progress.completedBytes > 500_000 })
            rig.transfers.cancel(item.id)
            #expect(await settled(item) == .cancelled)
            #expect(rig.server.children(of: "/home/tester").isEmpty)
        }
    }

    /// Pausing releases the connection, so the cleanup opens one of its own.
    @Test func cancelOfAPausedUploadRemovesItsPartial() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(4)
            let source = try rig.scratch.file("big.bin", pattern(3_000_000))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { item.progress.completedBytes > 500_000 })
            rig.transfers.pause(item.id)
            #expect(await wait { item.state == .paused })
            #expect(rig.server.children(of: "/home/tester").filter(Self.isStaging).count == 2)
            let connects = rig.transport.connectCount.get()
            rig.transfers.cancel(item.id)
            #expect(item.state == .cancelled)
            #expect(await wait { rig.server.children(of: "/home/tester").isEmpty }, "\(rig.server.children(of: "/home/tester"))")
            #expect(rig.transport.connectCount.get() == connects + 1)
        }
    }

    /// A cleanup that would have to ask the user gives up, and clearing the item tries again.
    @Test func aCleanupNeverAsksAndClearingTriesAgain() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(4)
            let source = try rig.scratch.file("big.bin", pattern(3_000_000))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { item.progress.completedBytes > 500_000 })
            rig.transfers.pause(item.id)
            #expect(await wait { item.state == .paused })
            rig.transport.enqueue(.prompt(.passwordAttempt(endpoint: Fixture.hop.endpoint, hop: 0, attempt: 1), expected: "secret"))
            rig.transfers.cancel(item.id)
            #expect(await wait { item.memory.openPartials.count == 1 })
            #expect(rig.server.children(of: "/home/tester").filter(Self.isStaging).count == 2)
            rig.transfers.clearFinished()
            #expect(rig.transfers.items.isEmpty)
            #expect(await wait { rig.server.children(of: "/home/tester").isEmpty }, "\(rig.server.children(of: "/home/tester"))")
        }
    }

    @Test func pausedDirectoryDownloadDoesNotResumeIntoAReplacedRoot() async throws {
        try await withRig { rig in
            rig.server.dataDelay = .milliseconds(20)
            rig.server.setDirectory("/home/tester/tree")
            rig.server.setFile("/home/tester/tree/a.bin", pattern(3_000_000))
            rig.server.setFile("/home/tester/tree/b.bin", pattern(3_000_000, seed: 9))
            let destination = rig.scratch.url.appendingPathComponent("downloads")
            let elsewhere = rig.scratch.url.appendingPathComponent("elsewhere")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            let item = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/tree", isDirectory: true, size: nil)], from: Self.target,
                to: destination).first)
            #expect(await wait { item.progress.completedBytes > 200_000 })
            rig.transfers.pause(item.id)
            #expect(await wait { item.state == .paused })
            let root = destination.appendingPathComponent("tree")
            try FileManager.default.moveItem(at: root, to: destination.appendingPathComponent("tree-moved"))
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: elsewhere)

            rig.transfers.resume(item.id)

            #expect(await settled(item) == .failed(.sftp(.typeMismatch(path: root.path))))
            #expect(rig.scratch.names("elsewhere").isEmpty)
        }
    }

    @Test func cancelOfADownloadRemovesTheLocalPartial() async throws {
        try await withRig { rig in
            // Slow enough that the download is still running under a loaded test run.
            rig.server.dataDelay = .milliseconds(20)
            rig.server.setFile("/home/tester/big.bin", pattern(6_000_000))
            let item = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/big.bin", isDirectory: false, size: 6_000_000)], from: Self.target,
                to: rig.scratch.url).first)
            #expect(await wait { item.progress.completedBytes > 500_000 })
            #expect(rig.scratch.names().contains { Self.isStaging($0) })
            rig.transfers.cancel(item.id)
            #expect(await settled(item) == .cancelled)
            #expect(rig.scratch.names().isEmpty)
        }
    }

    @Test func aTransferGivesUpAfterItsAttemptsWithGrowingDelays() async throws {
        let transport = FakeTransport()
        let clock = TestClock()
        let engine = SessionEngine(transport: transport, resolver: Fixture.resolver(), clock: clock)
        let scratch = try Scratch()
        defer { scratch.remove() }
        let refused = SSHError.connectionRefused(endpoint: Fixture.hop.endpoint)
        let attempts = 1 + ReconnectPolicy.transfers.maxAttempts
        for _ in 0..<attempts { transport.enqueue(.fail(refused)) }
        let item = try #require(
            engine.transfers.upload([try scratch.file("a", pattern(10))], to: "/home/tester", on: Self.target).first)
        #expect(await wait { item.state.isSettled })
        #expect(item.state == .failed(.reconnectGaveUp(.connectionLost)), "\(item.state)")
        #expect(clock.sleeps.get() == [1, 2, 4, 8, 16, 20, 20, 20, 20, 20].map(Duration.seconds))
        #expect(item.reconnectCount == ReconnectPolicy.transfers.maxAttempts)
        #expect(transport.connectCount.get() == attempts)
        await engine.shutdown(deadline: .seconds(1))
    }

    @Test func survivesADroppedConnection() async throws {
        try await withRig { rig in
            let data = pattern(6_000_000)
            let source = try rig.scratch.file("big.bin", data)
            rig.server.drop(afterDataBytes: 4_500_000)
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { item.state.isSettled })
            #expect(item.reconnectCount == 1)
            #expect(Self.isFinished(item.state), "\(item.state)")
            #expect(rig.server.data("/home/tester/big.bin") == data)
            #expect(item.resumedBytes > 0)
            #expect(rig.server.sessions.count >= 2)
        }
    }

    @Test func survivesALostConnectionDuringADirectory() async throws {
        try await withDeadline(.seconds(30), "The directory transfer") { try await survivesALostConnection() }
    }

    private func survivesALostConnection() async throws {
        try await withRig { rig in
            for index in 0..<30 { _ = try rig.scratch.file("tree/f\(index).bin", pattern(60_000, seed: UInt8(index))) }
            rig.server.drop(afterDataBytes: 700_000)
            let item = try #require(rig.transfers.upload([rig.scratch.url.appendingPathComponent("tree")], to: "/home/tester", on: Self.target).first)
            #expect(Self.isFinished(await settled(item)), "\(item.state)")
            for index in 0..<30 { #expect(rig.server.data("/home/tester/tree/f\(index).bin") == pattern(60_000, seed: UInt8(index))) }
            #expect(!rig.server.allPaths(under: "/home/tester").contains { Self.isStaging($0) && !$0.hasSuffix(".meta") })
            #expect(!rig.server.allPaths(under: "/home/tester").contains { $0.hasSuffix(".sftp-resume.meta") })
        }
    }

    /// A paused upload of `rig`, with its partial on the server.
    private func pausedUpload(_ rig: Rig) async throws -> TransferItem {
        rig.server.stallDataFrom = 1_000_000
        let source = try rig.scratch.file("big.bin", pattern(3_000_000))
        let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
        try #require(await wait { item.progress.completedBytes > 300_000 })
        rig.transfers.pause(item.id)
        try #require(await wait { item.state == .paused })
        return item
    }

    @Test func shutdownWaitsForTheCleanupOfACancelledItem() async throws {
        try await withRig { rig in
            let item = try await pausedUpload(rig)
            rig.transfers.cancel(item.id)
            await rig.engine.shutdown(deadline: .seconds(5))
            #expect(rig.server.children(of: "/home/tester").isEmpty)
            #expect(rig.transfers.pendingCleanups == 0)
        }
    }

    @Test func shutdownRightAfterCancellingARunningItemRemovesItsPartial() async throws {
        try await withRig { rig in
            rig.server.stallDataFrom = 1_000_000
            let source = try rig.scratch.file("big.bin", pattern(3_000_000))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            try #require(await wait { item.progress.completedBytes > 300_000 })
            rig.transfers.cancel(item.id)
            await rig.engine.shutdown(deadline: .seconds(5))
            #expect(rig.server.children(of: "/home/tester").isEmpty)
            #expect(item.state == .cancelled)
        }
    }

    @Test func shutdownCancelsACleanupThatHangs() async throws {
        try await withRig { rig in
            let item = try await pausedUpload(rig)
            rig.server.unanswered = [13]
            rig.transfers.cancel(item.id)
            let started = ContinuousClock.now
            await rig.engine.shutdown(deadline: .milliseconds(500))
            #expect(ContinuousClock.now - started < .seconds(3))
            #expect(rig.transfers.pendingCleanups == 0)
            #expect(rig.server.sessions.allSatisfy { $0.closed.get() })
            #expect(!rig.server.children(of: "/home/tester").isEmpty)
        }
    }

    @Test func nothingIsCleanedUpAfterShutdown() async throws {
        try await withRig { rig in
            let item = try await pausedUpload(rig)
            await rig.engine.shutdown(deadline: .seconds(2))
            let connects = rig.transport.connectCount.get()
            rig.transfers.remove(item.id)
            #expect(rig.transfers.pendingCleanups == 0)
            try await Task.sleep(for: .milliseconds(100))
            #expect(rig.transport.connectCount.get() == connects)
        }
    }

    @Test func cancelGivesUpOnAServerThatDoesNotAnswerTheCleanup() async throws {
        try await withRig { rig in
            rig.server.stallDataFrom = 1_000_000
            let source = try rig.scratch.file("big.bin", pattern(3_000_000))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            try #require(await wait { item.progress.completedBytes > 300_000 })
            rig.server.unanswered = [13]
            rig.transfers.cancel(item.id)
            #expect(await wait(.seconds(8)) { item.state == .cancelled }, "\(item.state)")
            rig.server.unanswered = []
        }
    }

    /// Partials stay so that the same transfer after the next launch continues them.
    @Test func shutdownCancelsAndKeepsThePartials() async throws {
        let rig = try rig()
        // Neither transfer may finish before the other one is under way.
        rig.server.stallDataFrom = 1_000_000
        let upload = try rig.scratch.file("up.bin", pattern(3_000_000))
        rig.server.setFile("/home/tester/down.bin", pattern(3_000_000))
        let items = rig.transfers.upload([upload], to: "/home/tester", on: Self.target)
            + rig.transfers.download([RemoteSource(path: "/home/tester/down.bin", isDirectory: false)], from: Self.target, to: rig.scratch.url.appendingPathComponent("in"))
        #expect(await wait { items.allSatisfy { $0.progress.completedBytes > 300_000 } })
        let started = ContinuousClock.now
        await rig.engine.shutdown(deadline: .seconds(3))
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(items.allSatisfy { $0.state == .cancelled })
        let remote = rig.server.children(of: "/home/tester")
        #expect(remote.filter(Self.isStaging).count == 2 && remote.contains("down.bin") && remote.count == 3, "\(remote)")
        let local = rig.scratch.names("in")
        #expect(!local.isEmpty && local.allSatisfy(Self.isStaging), "\(local)")
        #expect(rig.transport.last?.closed.get() == true)
        rig.scratch.remove()
    }

    @Test func failuresAreTyped() async throws {
        try await withRig { rig in
            rig.server.setDirectory("/srv/locked")
            rig.server.readOnly = ["/srv/locked"]
            let source = try rig.scratch.file("a.txt", Data("a".utf8))
            let denied = try #require(rig.transfers.upload([source], to: "/srv/locked", on: Self.target).first)
            let missing = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/none", isDirectory: false)], from: Self.target, to: rig.scratch.url).first)
            guard case .failed(.sftp(.serverStatus(let code, _))) = await settled(denied) else {
                Issue.record("\(denied.state)")
                return
            }
            #expect(code == .permissionDenied)
            guard case .failed(.sftp(.serverStatus(let missingCode, _))) = await settled(missing) else {
                Issue.record("\(missing.state)")
                return
            }
            #expect(missingCode == .noSuchFile)
            #expect(rig.server.children(of: "/srv/locked").isEmpty)

            rig.server.readOnly = []
            rig.transfers.retry(denied.id)
            #expect(Self.isFinished(await settled(denied)))
        }
    }

    @Test func historyDropsTheOldestFinishedItemsFirstAndKeepsPausedOnes() async throws {
        try await withRig { rig in
            rig.transfers.historyLimit = 2
            rig.transfers.maximumConcurrentTransfers = 1
            rig.server.setDirectory("/srv/locked")
            rig.server.readOnly = ["/srv/locked"]
            let source = try rig.scratch.file("a.txt", Data("a".utf8))
            @MainActor func upload(to directory: SFTPPath) async throws -> TransferItem {
                let item = try #require(rig.transfers.upload([source], to: directory, on: Self.target, policy: .overwrite).first)
                _ = await settled(item)
                return item
            }
            let paused = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            rig.transfers.pause(paused.id)
            #expect(await wait { paused.state == .paused })

            let failed = try await upload(to: "/srv/locked")
            let first = try await upload(to: "/home/tester")
            let second = try await upload(to: "/home/tester")
            let third = try await upload(to: "/home/tester")
            #expect(rig.transfers.items.map(\.id) == [paused.id, failed.id, third.id])
            #expect(rig.transfers.item(first.id) == nil && rig.transfers.item(second.id) == nil)

            let laterFailure = try await upload(to: "/srv/locked")
            #expect(rig.transfers.items.map(\.id) == [paused.id, failed.id, laterFailure.id])
            let lastFailure = try await upload(to: "/srv/locked")
            #expect(rig.transfers.items.map(\.id) == [paused.id, laterFailure.id, lastFailure.id])
            #expect(paused.state == .paused)
        }
    }

    @Test func entriesThatFailAreCountedAndTheRestGoesOn() async throws {
        try await withRig { rig in
            rig.server.setDirectory("/home/tester/tree")
            rig.server.setDirectory("/home/tester/tree/locked")
            rig.server.readOnly = ["/home/tester/tree/locked"]
            _ = try rig.scratch.file("tree/ok.txt", Data("ok".utf8))
            _ = try rig.scratch.file("tree/locked/no.txt", Data("no".utf8))
            let item = try #require(rig.transfers.upload(
                [rig.scratch.url.appendingPathComponent("tree")], to: "/home/tester", on: Self.target, policy: .overwrite).first)
            guard case .failed(.entries(let count, let first, let path)) = await settled(item) else {
                Issue.record("\(item.state)")
                return
            }
            #expect(count == 1)
            #expect(path == "locked/no.txt")
            #expect(first == .serverStatus(code: .permissionDenied, message: "Permission denied"))
            #expect(rig.server.data("/home/tester/tree/ok.txt") == Data("ok".utf8))
            #expect(item.failedEntries.count == 1)
        }
    }

    @Test func refusesNamesThatCollideLocally() async throws {
        try await withRig { rig in
            rig.server.setDirectory("/home/tester/d")
            rig.server.setSymlink("/home/tester/d/A", to: "/etc")
            rig.server.setDirectory("/home/tester/d/a")
            rig.server.setFile("/home/tester/d/a/passwd", Data("x".utf8))
            let item = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/d", isDirectory: true)], from: Self.target, to: rig.scratch.url).first)
            guard case .failed(.entries(let count, let first, _)) = await settled(item) else {
                Issue.record("\(item.state)")
                return
            }
            #expect(count == 1)
            #expect(first == .nameCollision(path: "a"))
            #expect(rig.scratch.names("d") == ["A"])
        }
    }

    /// Moves `url` aside and puts a link to `destination` in its place, once.
    private nonisolated static func swapForLink(_ url: URL, to destination: URL) {
        let files = FileManager.default
        let aside = url.appendingPathExtension("aside")
        guard !files.fileExists(atPath: aside.path) else { return }
        try? files.moveItem(at: url, to: aside)
        try? files.createSymbolicLink(at: url, withDestinationURL: destination)
    }

    private func uploadedSecrets(_ rig: Rig) -> [String] {
        rig.server.allPaths(under: "/home/tester").filter { rig.server.data($0) == Data("secret".utf8) }
    }

    @Test func aFolderSwappedForALinkDuringAnUploadIsNotFollowed() async throws {
        try await withRig { rig in
            _ = try rig.scratch.file("site/adir/inner.txt", Data("own".utf8))
            _ = try rig.scratch.file("outside/inner.txt", Data("secret".utf8))
            let folder = rig.scratch.url.appendingPathComponent("site/adir")
            let outside = rig.scratch.url.appendingPathComponent("outside")
            rig.server.onMakeDirectory = { path in
                if path == "/home/tester/site/adir" { Self.swapForLink(folder, to: outside) }
            }
            let item = try #require(rig.transfers.upload(
                [rig.scratch.url.appendingPathComponent("site")], to: "/home/tester", on: Self.target).first)
            guard case .failed(.entries(let count, _, let path)) = await settled(item) else {
                Issue.record("\(item.state)")
                return
            }
            #expect(count == 1 && path == "adir")
            #expect(uploadedSecrets(rig).isEmpty)
        }
    }

    @Test func aParentSwappedForALinkDuringAnUploadDoesNotRedirectItsFiles() async throws {
        try await withRig { rig in
            _ = try rig.scratch.file("site/sub/a.txt", Data("own".utf8))
            _ = try rig.scratch.file("outside/a.txt", Data("secret".utf8))
            let folder = rig.scratch.url.appendingPathComponent("site/sub")
            let outside = rig.scratch.url.appendingPathComponent("outside")
            rig.server.onLookup = { path in
                if path == "/home/tester/site/sub/a.txt" { Self.swapForLink(folder, to: outside) }
            }
            let item = try #require(rig.transfers.upload(
                [rig.scratch.url.appendingPathComponent("site")], to: "/home/tester", on: Self.target).first)
            let state = await settled(item)
            #expect(Self.isFinished(state), "\(state)")
            #expect(rig.server.data("/home/tester/site/sub/a.txt") == Data("own".utf8))
            #expect(uploadedSecrets(rig).isEmpty)
        }
    }

    @Test func aFileSwappedForALinkDuringAnUploadIsNotFollowed() async throws {
        try await withRig { rig in
            _ = try rig.scratch.file("site/a.txt", Data("own".utf8))
            _ = try rig.scratch.file("outside/a.txt", Data("secret".utf8))
            let file = rig.scratch.url.appendingPathComponent("site/a.txt")
            let outside = rig.scratch.url.appendingPathComponent("outside/a.txt")
            rig.server.onLookup = { path in
                if path == "/home/tester/site/a.txt" { Self.swapForLink(file, to: outside) }
            }
            let item = try #require(rig.transfers.upload(
                [rig.scratch.url.appendingPathComponent("site")], to: "/home/tester", on: Self.target).first)
            guard case .failed(.entries(let count, let first, let path)) = await settled(item) else {
                Issue.record("\(item.state)")
                return
            }
            #expect(count == 1 && path == "a.txt")
            #expect(first == .unsupportedFileType(path: "a.txt"), "\(first)")
            #expect(uploadedSecrets(rig).isEmpty)
        }
    }

    @Test func aFolderSwappedForALinkDuringADownloadKeepsFilesOutsideTheTarget() async throws {
        try await withRig { rig in
            rig.server.setDirectory("/home/tester/d")
            rig.server.setDirectory("/home/tester/d/sub")
            rig.server.setSymlink("/home/tester/d/sub/name", to: "elsewhere")
            let kept = try rig.scratch.file("outside/name", Data("keep".utf8))
            let folder = rig.scratch.url.appendingPathComponent("in/d/sub")
            let outside = rig.scratch.url.appendingPathComponent("outside")
            rig.server.onLookup = { path in
                if path == "/home/tester/d/sub/name" { Self.swapForLink(folder, to: outside) }
            }
            let item = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/d", isDirectory: true)], from: Self.target,
                to: rig.scratch.url.appendingPathComponent("in"), policy: .overwrite).first)
            guard case .failed(.entries(let count, _, let path)) = await settled(item) else {
                Issue.record("\(item.state)")
                return
            }
            #expect(count == 1 && path == "sub/name")
            #expect((try? Data(contentsOf: kept)) == Data("keep".utf8))
            #expect(rig.scratch.names("outside") == ["name"])
        }
    }

    @Test func connectionPromptsReachTheItem() async throws {
        try await withRig { rig in
            rig.transport.enqueue(.prompt(.hostKeyUnknown(endpoint: Fixture.hop.endpoint, keyType: "ED25519", fingerprint: "SHA256:x"), expected: nil))
            let source = try rig.scratch.file("a.txt", Data("a".utf8))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await wait { if case .waitingForUser(.hostKeyUnknown) = item.state { true } else { false } })
            rig.transfers.answer(.trust, for: item.id)
            #expect(Self.isFinished(await settled(item)))
        }
    }

    @Test func aServerWithoutSFTPFailsInWords() async throws {
        try await withRig { rig in
            rig.transport.sftp.set(nil)
            let source = try rig.scratch.file("a.txt", Data("a".utf8))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester", on: Self.target).first)
            #expect(await settled(item) == .failed(.sftpUnavailable))
            #expect(TransferFailure.sftpUnavailable.messageKey == "transfer.error.sftpUnavailable")
        }
    }

    @Test func clearFinishedKeepsFailedItems() async throws {
        try await withRig { rig in
            let good = try rig.scratch.file("a.txt", Data("a".utf8))
            let items = rig.transfers.upload([good, rig.scratch.url.appendingPathComponent("missing")], to: "/home/tester", on: Self.target)
            #expect(await wait { items.allSatisfy { $0.state.isSettled } })
            rig.transfers.clearFinished()
            #expect(rig.transfers.items.map(\.id) == [items[1].id])
        }
    }

    @Test func numbersNamesLikeFinder() {
        #expect(TransferNames.numbered("report.pdf", 2) == "report 2.pdf")
        #expect(TransferNames.numbered("archive.tar.gz", 3) == "archive 3.tar.gz")
        #expect(TransferNames.numbered(".bashrc", 2) == ".bashrc 2")
        #expect(TransferNames.numbered("Makefile", 2) == "Makefile 2")
        #expect(TransferNames.numbered("trailing.", 2) == "trailing. 2")
    }

}
