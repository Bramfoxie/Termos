import CryptoKit
import Darwin
import Foundation
import TermosSFTP
import TermosSSH
import Testing
@testable import TermosSession

/// Transfers against the `password` and `loss` containers of the TermosSSH fixture, started by
/// Tests/run-docker.sh. Large files are generated under TERMOS_TEST_TMP and removed afterwards.
@MainActor
@Suite("Docker transfers", .serialized, .enabled(if: DockerEnvironment.enabled, "run Tests/run-docker.sh"))
struct TransferDockerTests {
    static let policy = ReconnectPolicy(
        base: .milliseconds(500), cap: .seconds(2), maxAttempts: 40, stablePeriod: .seconds(60), jitter: 0.2)
    static let target = ConnectTarget.host(Fixture.hostID)
    static let home: SFTPPath = "/home/tester"

    struct Rig {
        let engine: SessionEngine
        let container: String
        let scratch: Scratch
        let state: String
        @MainActor var transfers: TransferEngine { engine.transfers }
    }

    /// Empties /home/tester/t before and after the body, unless told to keep what is there.
    func withRig(
        _ name: String = "password", keepingBefore: Bool = false, keepingAfter: Bool = false,
        _ body: (Rig) async throws -> Void
    ) async throws {
        let endpoint = try DockerEnvironment.endpoint(name)
        let state = try DockerEnvironment.stateDirectory()
        let transport = OpenSSHTransport(configuration: OpenSSHConfiguration(
            stateDirectory: state + "/ssh", askpassPath: DockerEnvironment.askpass, promptTimeout: 60))
        let engine = SessionEngine(
            transport: transport,
            resolver: DirectResolver(
                routes: [Self.target: ConnectionRoute(hops: [RouteHop(name: "target", endpoint: endpoint)])],
                credentials: [endpoint: [.password("fixture-pass")]]),
            transferPolicy: Self.policy)
        let rig = Rig(engine: engine, container: try DockerEnvironment.container(name), scratch: try Scratch(), state: state)
        var failure: Error?
        do {
            if !keepingBefore { try shell(rig, "rm -rf /home/tester/t && mkdir /home/tester/t") }
            try await body(rig)
        } catch { failure = error }
        await engine.shutdown(deadline: .seconds(10))
        rig.scratch.remove()
        try? FileManager.default.removeItem(atPath: state)
        if !keepingAfter || failure != nil { _ = try? shell(rig, "rm -rf /home/tester/t && mkdir /home/tester/t") }
        if let failure { throw failure }
    }

    /// Runs a command in the container as the test user.
    @discardableResult
    func shell(_ rig: Rig, _ command: String) throws -> String {
        try DockerEnvironment.docker("exec", "-u", "tester", rig.container, "sh", "-c", command)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Trusts the host key and waits for the item to settle, sampling resident memory.
    func settle(_ item: TransferItem, in rig: Rig, timeout: Duration = .seconds(120), peak: inout Int) async -> TransferState {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !item.state.isSettled {
            if case .waitingForUser(let prompt) = item.state, prompt.isHostKey {
                rig.transfers.answer(.trust, for: item.id)
            }
            peak = max(peak, residentMemory())
            try? await Task.sleep(for: .milliseconds(20))
        }
        return item.state
    }

    func settle(_ item: TransferItem, in rig: Rig, timeout: Duration = .seconds(120)) async -> TransferState {
        var peak = 0
        return await settle(item, in: rig, timeout: timeout, peak: &peak)
    }

    static func isFinished(_ state: TransferState) -> Bool {
        if case .finished = state { return true }
        return false
    }

    /// Writes `size` bytes of varied data and returns its SHA-256.
    func generate(_ url: URL, size: Int) throws -> String {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var block = [UInt8](repeating: 0, count: 1 << 20)
        for index in block.indices { block[index] = UInt8.random(in: 0...255) }
        var written = 0
        var counter: UInt64 = 0
        while written < size {
            withUnsafeBytes(of: counter) { block.replaceSubrange(0..<8, with: $0) }
            counter += 1
            let chunk = Data(block.prefix(min(block.count, size - written)))
            hasher.update(data: chunk)
            try handle.write(contentsOf: chunk)
            written += chunk.count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func checksum(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let done = try autoreleasepool { () throws -> Bool in
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return true }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func remoteChecksum(_ rig: Rig, _ path: String) throws -> String {
        String(try shell(rig, "sha256sum '\(path)'").prefix(64))
    }

    @Test("A 2 GiB file goes up and back with the same checksum and bounded memory", .timeLimit(.minutes(15)))
    func largeFile() async throws {
        try await withRig { rig in
            let size = 2 << 30
            let source = rig.scratch.url.appendingPathComponent("big.bin")
            let sum = try generate(source, size: size)
            let baseline = residentMemory()

            var peak = baseline
            let started = ContinuousClock.now
            let up = try #require(rig.transfers.upload([source], to: "/home/tester/t", on: Self.target).first)
            let upState = await settle(up, in: rig, timeout: .seconds(600), peak: &peak)
            let upTime = ContinuousClock.now - started
            #expect(Self.isFinished(upState), "\(upState)")
            #expect(try remoteChecksum(rig, "/home/tester/t/big.bin") == sum)
            try FileManager.default.removeItem(at: source)

            let back = rig.scratch.url.appendingPathComponent("back")
            let downStarted = ContinuousClock.now
            let down = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/t/big.bin", isDirectory: false, size: UInt64(size))],
                from: Self.target, to: back).first)
            let downState = await settle(down, in: rig, timeout: .seconds(600), peak: &peak)
            let downTime = ContinuousClock.now - downStarted
            #expect(Self.isFinished(downState), "\(downState)")
            #expect(try checksum(back.appendingPathComponent("big.bin")) == sum)

            let growth = peak - baseline
            print("TRANSFER-MEASURE upload \(Self.rate(size, upTime)) MB/s in \(upTime), download \(Self.rate(size, downTime)) MB/s in \(downTime), baseline \(baseline >> 20) MiB, peak \(peak >> 20) MiB, growth \(growth >> 20) MiB")
            #expect(growth < 256 << 20, "resident memory grew by \(growth >> 20) MiB")
        }
    }

    static func rate(_ bytes: Int, _ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return String(format: "%.1f", Double(bytes) / 1_048_576 / max(seconds, 0.001))
    }

    @Test("A tree of 5,000 small files goes up and back", .timeLimit(.minutes(10)))
    func manyFiles() async throws {
        try await withRig { rig in
            let tree = rig.scratch.url.appendingPathComponent("tree")
            for directory in 0..<50 {
                let folder = tree.appendingPathComponent("d\(directory)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for file in 0..<100 {
                    try Data("file \(directory)/\(file)\n".utf8).write(to: folder.appendingPathComponent("f\(file).txt"))
                }
            }
            let started = ContinuousClock.now
            let up = try #require(rig.transfers.upload([tree], to: "/home/tester/t", on: Self.target).first)
            let upState = await settle(up, in: rig, timeout: .seconds(500))
            let upTime = ContinuousClock.now - started
            #expect(Self.isFinished(upState), "\(upState)")
            #expect(up.progress.completedFiles == 5000)
            #expect(try shell(rig, "find /home/tester/t/tree -type f | wc -l") == "5000")
            #expect(try shell(rig, "cat /home/tester/t/tree/d49/f99.txt") == "file 49/99")

            let back = rig.scratch.url.appendingPathComponent("back")
            let downStarted = ContinuousClock.now
            let down = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/t/tree", isDirectory: true)], from: Self.target, to: back).first)
            let downState = await settle(down, in: rig, timeout: .seconds(500))
            let downTime = ContinuousClock.now - downStarted
            #expect(Self.isFinished(downState), "\(downState)")
            let files = FileManager.default.enumerator(atPath: back.appendingPathComponent("tree").path)?
                .compactMap { $0 as? String }.filter { $0.hasSuffix(".txt") }.count
            #expect(files == 5000)
            print("TRANSFER-MEASURE 5000 files: upload \(upTime), download \(downTime)")
        }
    }

    @Test("An upload resumes after the connection is killed", .timeLimit(.minutes(5)))
    func resumesAfterDrop() async throws {
        try await withRig("loss") { rig in
            let size = 400 << 20
            let source = rig.scratch.url.appendingPathComponent("resume.bin")
            let sum = try generate(source, size: size)
            let item = try #require(rig.transfers.upload([source], to: "/home/tester/t", on: Self.target).first)
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now < deadline, item.progress.completedBytes < UInt64(size / 3), !item.state.isSettled {
                if case .waitingForUser(let prompt) = item.state, prompt.isHostKey {
                    rig.transfers.answer(.trust, for: item.id)
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            #expect(!item.state.isSettled)
            _ = try? DockerEnvironment.docker("exec", rig.container, "pkill", "-KILL", "-u", "tester")
            let state = await settle(item, in: rig, timeout: .seconds(180))
            #expect(Self.isFinished(state), "\(state)")
            #expect(item.reconnectCount >= 1)
            #expect(try remoteChecksum(rig, "/home/tester/t/resume.bin") == sum)
            #expect(try shell(rig, "ls -A /home/tester/t") == "resume.bin")
            print("TRANSFER-MEASURE resume: reconnects \(item.reconnectCount), resumed \(item.resumedBytes >> 20) MiB of \(size >> 20) MiB")
        }
    }

    /// Uploads until about a third is on the server.
    func startUpload(_ source: URL, size: Int, in rig: Rig) async throws -> TransferItem {
        let item = try #require(rig.transfers.upload([source], to: "/home/tester/t", on: Self.target).first)
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline, item.progress.completedBytes < UInt64(size / 3), !item.state.isSettled {
            if case .waitingForUser(let prompt) = item.state, prompt.isHostKey {
                rig.transfers.answer(.trust, for: item.id)
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(!item.state.isSettled)
        return item
    }

    @Test("A cancelled upload removes its partial, a quit keeps it for the next upload", .timeLimit(.minutes(5)))
    func cancelRemovesAndQuitKeepsThePartial() async throws {
        let size = 1 << 30
        let scratch = try Scratch()
        defer { scratch.remove() }
        let source = scratch.url.appendingPathComponent("big.bin")
        let sum = try generate(source, size: size)

        try await withRig(keepingAfter: true) { rig in
            let item = try await startUpload(source, size: size, in: rig)
            rig.transfers.cancel(item.id)
            #expect(await settle(item, in: rig) == .cancelled)
            #expect(try shell(rig, "ls -A /home/tester/t") == "")

            let paused = try await startUpload(source, size: size, in: rig)
            rig.transfers.pause(paused.id)
            let stopped = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < stopped, paused.state != .paused { try? await Task.sleep(for: .milliseconds(20)) }
            #expect(paused.state == .paused)
            #expect(try shell(rig, "ls -A /home/tester/t").split(separator: "\n").count == 2)
            rig.transfers.cancel(paused.id)
            let emptied = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < emptied, try shell(rig, "ls -A /home/tester/t") != "" {
                try? await Task.sleep(for: .milliseconds(200))
            }
            #expect(try shell(rig, "ls -A /home/tester/t") == "")

            let quit = try await startUpload(source, size: size, in: rig)
            await rig.transfers.shutdown(deadline: .seconds(10))
            #expect(quit.state == .cancelled)
            let left = try shell(rig, "ls -A /home/tester/t").split(separator: "\n")
            #expect(left.count == 2 && left.allSatisfy { $0.hasPrefix(".big.bin.") }, "\(left)")
        }
        try await withRig(keepingBefore: true) { rig in
            let item = try #require(rig.transfers.upload([source], to: "/home/tester/t", on: Self.target).first)
            #expect(Self.isFinished(await settle(item, in: rig, timeout: .seconds(180))), "\(item.state)")
            #expect(item.resumedBytes > 0)
            #expect(try remoteChecksum(rig, "/home/tester/t/big.bin") == sum)
            #expect(try shell(rig, "ls -A /home/tester/t") == "big.bin")
        }
    }

    static let oddNames = [
        "Привет мир.txt", "e\u{301}cole.txt", "日本語 ファイル.md", "emoji 🚀.bin", "spaces  in  name .txt",
        "quote ' and \" here", "-leading-dash", "#%&*?<>|.txt", ".hidden", "back\\slash", "tab\tname",
    ]

    @Test("Unicode and odd names, a symlink and an empty folder survive a round trip", .timeLimit(.minutes(3)))
    func oddNamesAndLinks() async throws {
        try await withRig { rig in
            let tree = rig.scratch.url.appendingPathComponent("odd")
            try FileManager.default.createDirectory(at: tree.appendingPathComponent("empty dir"), withIntermediateDirectories: true)
            for (index, name) in Self.oddNames.enumerated() {
                try Data("content \(index)".utf8).write(to: tree.appendingPathComponent(name))
            }
            try FileManager.default.createSymbolicLink(
                atPath: tree.appendingPathComponent("link to russian").path, withDestinationPath: "Привет мир.txt")
            let up = try #require(rig.transfers.upload([tree], to: "/home/tester/t", on: Self.target).first)
            let upState = await settle(up, in: rig)
            #expect(Self.isFinished(upState), "\(upState)")
            #expect(try shell(rig, "readlink '/home/tester/t/odd/link to russian'") == "Привет мир.txt")
            #expect(try shell(rig, "cat '/home/tester/t/odd/Привет мир.txt'") == "content 0")
            #expect(try shell(rig, "test -d '/home/tester/t/odd/empty dir' && echo yes") == "yes")
            let remoteCount = try shell(rig, "find /home/tester/t/odd -mindepth 1 -maxdepth 1 | wc -l")
            #expect(remoteCount == String(Self.oddNames.count + 2))

            let back = rig.scratch.url.appendingPathComponent("back")
            let down = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/t/odd", isDirectory: true)], from: Self.target, to: back).first)
            let downState = await settle(down, in: rig)
            #expect(Self.isFinished(downState), "\(downState)")
            for (index, name) in Self.oddNames.enumerated() {
                let text = try? String(contentsOf: back.appendingPathComponent("odd").appendingPathComponent(name), encoding: .utf8)
                #expect(text == "content \(index)", "\(name)")
            }
            let link = try FileManager.default.destinationOfSymbolicLink(
                atPath: back.appendingPathComponent("odd/link to russian").path)
            #expect(link == "Привет мир.txt")
        }
    }

    @Test("A read-only target fails in words and leaves nothing behind", .timeLimit(.minutes(3)))
    func readOnlyTarget() async throws {
        try await withRig { rig in
            try shell(rig, "mkdir -p /home/tester/t/locked && chmod 555 /home/tester/t/locked")
            let source = try rig.scratch.file("note.txt", Data("hello".utf8))
            let item = try #require(rig.transfers.upload([source], to: "/home/tester/t/locked", on: Self.target).first)
            let state = await settle(item, in: rig)
            guard case .failed(let failure) = state else {
                Issue.record("expected a failure, got \(state)")
                return
            }
            guard case .sftp(.serverStatus(code: .permissionDenied, _)) = failure else {
                Issue.record("expected permission denied, got \(failure)")
                return
            }
            #expect(try shell(rig, "ls -A /home/tester/t/locked") == "")
            try shell(rig, "chmod 755 /home/tester/t/locked")

            // A local read-only folder refuses a download the same way.
            let locked = rig.scratch.url.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try shell(rig, "echo remote > /home/tester/t/remote.txt")
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
            let down = try #require(rig.transfers.download(
                [RemoteSource(path: "/home/tester/t/remote.txt", isDirectory: false)], from: Self.target, to: locked).first)
            let downState = await settle(down, in: rig)
            guard case .failed = downState else {
                Issue.record("expected a failure, got \(downState)")
                return
            }
            #expect(rig.scratch.names("locked").isEmpty)
        }
    }
}
