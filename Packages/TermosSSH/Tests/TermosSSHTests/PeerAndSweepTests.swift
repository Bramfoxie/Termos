@testable import TermosSSH
import Foundation
import Testing

@Suite("Askpass peers", .serialized)
struct AskPassServerTests {
    @Test func reserveSkipsOccupiedDirectory() throws {
        let root = try TestSupport.makeDirectory(named: "lease")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let endpoint = SSHEndpoint(host: "localhost", username: "test")
        let occupied = SSHConnectionPaths.make(stateDirectory: root, endpoint: endpoint, id: "first")
        let available = SSHConnectionPaths.make(stateDirectory: root, endpoint: endpoint, id: "second")
        let first = try RuntimeLease(directory: occupied.directory)
        var candidates = [occupied, available].makeIterator()
        let (reserved, second) = try RuntimeLease.reserve { candidates.next()! }
        #expect(reserved.directory == available.directory)
        withExtendedLifetime((first, second)) {
            #expect(FileManager.default.fileExists(atPath: occupied.directory + "/owner"))
            #expect(FileManager.default.fileExists(atPath: available.directory + "/owner"))
        }
    }

    @Test func helperChecksListenerAndConsumesOnlyOnce() async throws {
        let directory = try TestSupport.makeDirectory(named: "peer")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let helper = try TestSupport.askpassPath()
        let socket = directory + "/peer"
        let calls = LockedArray<String>()
        let server = AskPassServer(socketPath: socket, token: "one", answerTimeout: .seconds(3)) { _, text in
            calls.append(text)
            return "secret"
        }
        try server.start()
        defer { server.stop() }
        let env = ["TERMOS_LISTENER": String(getpid()), "TERMOS_ASKPASS_TOKEN": "one", "TERMOS_ASKPASS_SOCK": socket]
        let script = """
        TERMOS_LISTENER=1 "$1" spoofed || :
        TERMOS_ASKPASS_TOKEN=bad "$1" invalid || :
        SSH_ASKPASS_PROMPT=confirm "$1" confirmation || :
        "$1" first || exit 1
        "$1" repeated && exit 2
        exit 0
        """
        let result = try await ProcessRunner.run(path: "/bin/sh", arguments: ["-c",script,"sh",helper],
            environment: env, timeout: 5, started: { server.bindChild($0, helper: helper) })
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data("secret".utf8))
        #expect(calls.all == ["first"])
        await server.finish()
    }

    @Test func existingPathSurvives() throws {
        let root = try TestSupport.makeDirectory(named: "path")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let file = root + "/existing"
        try "preserve".write(toFile: file, atomically: true, encoding: .utf8)
        let server = AskPassServer(socketPath: file, token: "unused", answerTimeout: .seconds(1)) { _,_ in nil }
        #expect(throws: SSHError.self) { try server.start() }
        server.stop()
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "preserve")
    }

    @Test func timedOutInteractiveRequestEndsPhase() async throws {
        let directory = try TestSupport.makeDirectory(named: "interactive")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let helper = try TestSupport.askpassPath()
        let socket = directory + "/peer"
        let pending = LockedArray<CheckedContinuation<String?, Never>>()
        defer { for reply in pending.all { reply.resume(returning: "late-answer") } }
        let server = AskPassServer(
            socketPath: socket, interactive: true, token: "one", answerTimeout: .milliseconds(200)
        ) { _, _ in
            await withCheckedContinuation { pending.append($0) }
        }
        try server.start()
        defer { server.stop() }
        let env = [
            "TERMOS_LISTENER": String(getpid()), "TERMOS_ASKPASS_TOKEN": "one",
            "TERMOS_ASKPASS_SOCK": socket,
        ]
        let result = try await ProcessRunner.run(
            path: "/bin/sh", arguments: [
                "-c", "\"$1\" first && exit 1; \"$1\" second && exit 1; exit 0", "sh", helper,
            ], environment: env, timeout: 5, started: { server.bindChild($0, helper: helper) })
        await server.finish()
        #expect(result.exitCode == 0)
        #expect(result.stdout.isEmpty)
        #expect(pending.all.count == 1)
    }

    @Test func hangingHandlerDoesNotKeepServer() async throws {
        let helper = try TestSupport.askpassPath()
        let pending = LockedArray<CheckedContinuation<String?, Never>>()
        defer { for reply in pending.all { reply.resume(returning: "late-answer") } }
        weak var released: AskPassServer?
        do {
            let server = AskPassServer(interactive: true, token: "one", answerTimeout: .milliseconds(200)) { _, _ in
                await withCheckedContinuation { pending.append($0) }
            }
            released = server
            try server.start()
            let env = [
                "TERMOS_LISTENER": String(getpid()), "TERMOS_ASKPASS_TOKEN": "one",
                "TERMOS_ASKPASS_SOCK": server.socketPath,
            ]
            let result = try await ProcessRunner.run(
                path: "/bin/sh", arguments: ["-c", "\"$1\" first; exit $?", "sh", helper], environment: env,
                timeout: 5, started: { server.bindChild($0, helper: helper) })
            #expect(result.exitCode != 0)
            await server.finish()
            #expect(!FileManager.default.fileExists(atPath: server.socketPath))
        }
        let end = ContinuousClock.now + .seconds(2)
        while released != nil, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil)
        #expect(pending.all.count == 1)
    }

    @Test("Matching token without child identity is rejected")
    func goodToken() async throws {
        let directory = try TestSupport.makeDirectory(named: "askpass")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = AskPassServer(
            socketPath: "\(directory)/sock", token: "s3cret",
            answerTimeout: .seconds(10)) { _, _ in "hunter2" }
        try server.start()
        defer { server.stop() }
        let fd = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(fd) }
        let request = AskPassFraming.formatRequest(token: "s3cret", kind: "", text: "prompt")
        try writeAll(fd: fd, request)
        let reply = try readUntilEOF(fd: fd, timeout: 5)
        #expect(reply.isEmpty)
    }

    /// Authorizes the test process itself as the server's bound child, so
    /// a test can hold a raw connection open and watch when it closes.
    private func bindSelf(_ server: AskPassServer) throws {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(getpid(), &path, UInt32(path.count)) > 0 else { throw TestError.socket }
        let executable = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        server.bindChild(getppid(), helper: executable)
    }

    @Test("Only the right token from an authorized peer gets an answer")
    func badToken() async throws {
        let directory = try TestSupport.makeDirectory(named: "askpass")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let calls = LockedArray<String>()
        let server = AskPassServer(
            socketPath: "\(directory)/sock", token: "s3cret",
            answerTimeout: .seconds(10)) { _, text in
            calls.append(text)
            return "hunter2"
        }
        try server.start()
        defer { server.stop() }
        try bindSelf(server)
        let wrong = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(wrong) }
        try writeAll(fd: wrong, AskPassFraming.formatRequest(token: "wrong", kind: "", text: "prompt"))
        #expect(try readUntilEOF(fd: wrong, timeout: 2).isEmpty)
        #expect(calls.all.isEmpty)
        let right = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(right) }
        try writeAll(fd: right, AskPassFraming.formatRequest(token: "s3cret", kind: "", text: "prompt"))
        #expect(try readUntilEOF(fd: right, timeout: 2) == AskPassFraming.formatAnswer("hunter2"))
        #expect(calls.all == ["prompt"])
    }

    @Test("Oversize frame is refused from its header while the writer stays open")
    func oversizeFrame() async throws {
        let directory = try TestSupport.makeDirectory(named: "askpass")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let calls = LockedArray<String>()
        let server = AskPassServer(
            socketPath: "\(directory)/sock", token: "s3cret",
            answerTimeout: .seconds(10)) { _, text in
            calls.append(text)
            return "hunter2"
        }
        try server.start()
        defer { server.stop() }
        try bindSelf(server)
        let fd = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(fd) }
        try writeAll(fd: fd, Data("v1\ns3cret\n\n5000000\n".utf8))
        // The generic frame deadline is 5 seconds; closing well before it
        // shows the stated length alone ended the request.
        #expect(try readUntilEOF(fd: fd, timeout: 1).isEmpty)
        #expect(calls.all.isEmpty)
        let control = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(control) }
        try writeAll(fd: control, AskPassFraming.formatRequest(token: "s3cret", kind: "", text: "prompt"))
        #expect(try readUntilEOF(fd: control, timeout: 2) == AskPassFraming.formatAnswer("hunter2"))
        #expect(calls.all == ["prompt"])
    }
}

@Suite("Stale sweep", .serialized)
struct StaleSweepTests {
    @Test("Sweep preserves unknown and leased directories")
    func sweep() async throws {
        let state = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let unknown = state + "/c-abcdefghijklmnop"
        try SSHRuntimeValidation.prepareSocketDirectory(unknown)
        try Data("keep".utf8).write(to: URL(fileURLWithPath: unknown + "/marker"))
        let live = state + "/c-1234567890123456"
        let lease = try RuntimeLease(directory: live)
        #expect(throws: (any Error).self) { try RuntimeLease(directory: live) }
        SSHStaleSweep.sweep(stateDirectory: state)
        withExtendedLifetime(lease) {
            #expect(FileManager.default.fileExists(atPath: live + "/owner"))
            #expect(FileManager.default.fileExists(atPath: unknown + "/marker"))
        }
    }

    @Test func sweepRequiresDeadOwnerAndReadableChildRecords() async throws {
        let state = try TestSupport.makeDirectory(named: "stale")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let directory = state + "/c-0123456789abcdef"
        try SSHRuntimeValidation.prepareSocketDirectory(directory)
        let child = try SpawnedProcess(
            path: "/bin/sleep", arguments: ["30"], environment: nil,
            pipeStdout: false, pipeStderr: false, pipeStdin: false)
        defer { child.kill() }
        let owner = try #require(ProcessIdentity.lookup(child.pid))
        let marker = directory + "/owner"
        let fd = open(marker, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var info = stat()
        try #require(fstat(fd, &info) == 0)
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(
            contentsOf: JSONEncoder().encode(LeaseRecord(directory: directory, owner: owner, inode: info.st_ino)))
        SSHStaleSweep.sweep(stateDirectory: state)
        #expect(FileManager.default.fileExists(atPath: marker))
        child.kill()
        _ = await child.child.join()
        let deadline = ContinuousClock.now + .seconds(3)
        while !owner.isProvenGone, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(owner.isProvenGone)
        let fifo = directory + "/child-123"
        try #require(mkfifo(fifo, 0o600) == 0)
        SSHStaleSweep.sweep(stateDirectory: state)
        #expect(FileManager.default.fileExists(atPath: marker))
        try #require(unlink(fifo) == 0)
        let unrelated = directory + "/notes.txt"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: unrelated))
        SSHStaleSweep.sweep(stateDirectory: state)
        #expect(FileManager.default.fileExists(atPath: unrelated))
        #expect(FileManager.default.fileExists(atPath: marker))
        try #require(unlink(unrelated) == 0)
        SSHStaleSweep.sweep(stateDirectory: state)
        let sweptBy = ContinuousClock.now + .seconds(3)
        while FileManager.default.fileExists(atPath: directory), ContinuousClock.now < sweptBy {
            try await Task.sleep(for: .milliseconds(5))
            SSHStaleSweep.sweep(stateDirectory: state)
        }
        let remains = FileManager.default.fileExists(atPath: directory)
        #expect(!remains)
    }
}

extension StaleSweepTests {
    @Test func recycledPIDsDoNotKeepDirectories() async throws {
        let state = try TestSupport.makeDirectory(named: "recycled")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let directory = state + "/c-recycledpid00000"
        try SSHRuntimeValidation.prepareSocketDirectory(directory)
        let live = try #require(ProcessIdentity.lookup(getpid()))
        let recycled = ProcessIdentity(pid: live.pid, parent: live.parent, seconds: 1, micros: 0)
        let marker = directory + "/owner"
        let fd = open(marker, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        var info = stat()
        try #require(fstat(fd, &info) == 0)
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(
            contentsOf: JSONEncoder().encode(LeaseRecord(directory: directory, owner: recycled, inode: info.st_ino)))
        Darwin.close(fd)
        try JSONEncoder().encode(live).write(to: URL(fileURLWithPath: directory + "/child-\(live.pid)"))
        SSHStaleSweep.sweep(stateDirectory: state)
        #expect(FileManager.default.fileExists(atPath: marker), "a live child keeps the directory")
        try JSONEncoder().encode(recycled).write(to: URL(fileURLWithPath: directory + "/child-\(live.pid)"))
        // A child that another test forks can hold the marker lock until it execs, and the sweep
        // then skips the directory.
        let sweptBy = ContinuousClock.now + .seconds(3)
        repeat {
            SSHStaleSweep.sweep(stateDirectory: state)
            guard FileManager.default.fileExists(atPath: directory) else { break }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < sweptBy
        #expect(!FileManager.default.fileExists(atPath: directory))
    }

    @Test func oldUnmarkedDirectoriesArePreserved() async throws {
        let state = try TestSupport.makeDirectory(named: "unmarked")
        defer { try? FileManager.default.removeItem(atPath: state) }
        func make(_ name: String, age: TimeInterval) throws -> String {
            let directory = state + "/" + name
            try SSHRuntimeValidation.prepareSocketDirectory(directory)
            try Data("x".utf8).write(to: URL(fileURLWithPath: directory + "/.owner"))
            var times = [timeval](repeating: timeval(tv_sec: time(nil) - Int(age), tv_usec: 0), count: 2)
            try #require(utimes(directory, &times) == 0)
            return directory
        }
        let fresh = try make("c-freshunmarked000", age: 60)
        let old = try make("c-oldunmarked00000", age: 2 * 86400)
        let held = try make("c-heldunmarked0000", age: 2 * 86400)
        let lock = open(held + "/.owner", O_RDONLY | O_CLOEXEC)
        try #require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        defer { Darwin.close(lock) }
        var times = [timeval](repeating: timeval(tv_sec: time(nil) - 2 * 86400, tv_usec: 0), count: 2)
        try #require(utimes(held, &times) == 0)
        SSHStaleSweep.sweep(stateDirectory: state)
        #expect(FileManager.default.fileExists(atPath: fresh))
        #expect(FileManager.default.fileExists(atPath: old))
        #expect(FileManager.default.fileExists(atPath: held))
    }
}

private func unixConnect(path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TestError.socket }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    path.withCString { src in
        withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
            _ = strncpy(dst, src, cap - 1)
        }
    }
    let length = socklen_t(MemoryLayout<sa_family_t>.size + path.utf8.count + 1)
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
    }
    guard ok == 0 else {
        Darwin.close(fd)
        throw TestError.socket
    }
    return fd
}

private func writeAll(fd: Int32, _ data: Data) throws {
    var off = 0
    let bytes = [UInt8](data)
    while off < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
        if count < 0 {
            if errno == EINTR { continue }
            throw TestError.socket
        }
        off += count
    }
}

private func readUntilEOF(fd: Int32, timeout: TimeInterval) throws -> Data {
    var out = Data()
    let deadline = Date().addingTimeInterval(timeout)
    var chunk = [UInt8](repeating: 0, count: 4096)
    while Date() < deadline {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 100) > 0 else { continue }
        let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, 4096) }
        if count == 0 { return out }
        if count < 0 {
            if errno == EINTR { continue }
            throw TestError.socket
        }
        out.append(contentsOf: chunk[..<count])
    }
    throw SSHError.unknown(text: "Peer did not close before deadline")
}
