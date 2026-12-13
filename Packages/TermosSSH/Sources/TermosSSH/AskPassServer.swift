import Foundation
import TermosPTY

struct AskPassRequest: Sendable {
    var kind: String
    var text: String
}

enum AskPassFraming {
    static let version = "v1"
    static let maxBodyBytes = 1_000_000

    static func formatRequest(token: String, kind: String, text: String) -> Data {
        let body = Data(text.utf8)
        var out = Data()
        out.append(Data("\(version)\n".utf8))
        out.append(Data("\(token)\n".utf8))
        out.append(Data("\(kind)\n".utf8))
        out.append(Data("\(body.count)\n".utf8))
        out.append(body)
        return out
    }

    static func parseRequest(_ data: Data) -> (request: AskPassRequest, token: String, rest: Data)? {
        var lines: [Data] = []
        var remainder = data
        for _ in 0..<4 {
            guard let end = remainder.firstIndex(of: 0x0A) else { return nil }
            lines.append(Data(remainder[..<end]))
            remainder = Data(remainder[remainder.index(after: end)...])
        }
        guard lines.count == 4,
            String(data: lines[0], encoding: .utf8) == version
        else {
            return nil
        }
        guard let token = String(data: lines[1], encoding: .utf8),
            let kind = String(data: lines[2], encoding: .utf8),
            let length = Int(String(data: lines[3], encoding: .utf8) ?? ""),
            length >= 0, length <= maxBodyBytes,
            remainder.count >= length
        else {
            return nil
        }
        let body = remainder.prefix(length)
        let rest = remainder.dropFirst(length)
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        return (AskPassRequest(kind: kind, text: text), token, Data(rest))
    }

    static func formatAnswer(_ answer: String?) -> Data {
        guard let answer else { return Data("ERR\n".utf8) }
        let body = Data(answer.utf8)
        return Data("\(body.count)\n".utf8) + body
    }

    static func parseAnswer(_ data: Data) -> Data?? {
        if data.starts(with: Data("ERR\n".utf8)) {
            return .some(nil)
        }
        guard let end = data.firstIndex(of: 0x0A),
            let length = Int(String(data: data[..<end], encoding: .utf8) ?? ""),
            length >= 0, length <= maxBodyBytes
        else {
            return nil
        }
        let rest = data[data.index(after: end)...]
        guard rest.count >= length else { return nil }
        return .some(.some(Data(rest.prefix(length))))
    }

    /// Returns the declared body length once the four header lines are in.
    /// Lets the server refuse an oversize frame before its body arrives.
    static func statedLength(_ data: Data) -> Int? {
        var remainder = data
        for _ in 0..<4 {
            guard let end = remainder.firstIndex(of: 0x0A) else { return nil }
            remainder = Data(remainder[remainder.index(after: end)...])
        }
        let header = data.dropLast(remainder.count)
        let lines = header.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard lines.count >= 4 else { return nil }
        return Int(String(decoding: lines[3], as: UTF8.self))
    }
}

final class AskPassServer: @unchecked Sendable {
    typealias Responder = @Sendable (String, String) async -> String?

    private(set) var socketPath: String
    private let lease: RuntimeLease?
    var clientPath: String { lease == nil ? socketPath : (socketPath as NSString).lastPathComponent }
    private var ownedDirectory: String?
    private var expected: ProcessIdentity?
    private var helper: String?
    private var supervisedExecutable: String?
    private var consumed = false
    private let interactive: Bool
    private var clientFD: Int32 = -1
    private var pending: Task<Void, Never>?
    private var promptStarted: ContinuousClock.Instant?
    private var promptDuration: Duration = .zero
    private var timedOut = false
    private let done = DispatchGroup()

    var promptTimedOut: Bool { lock.withLock { timedOut } }

    func promptTime(at now: ContinuousClock.Instant) -> Duration {
        lock.withLock { promptDuration + (promptStarted?.duration(to: now) ?? .zero) }
    }

    func bindChild(_ pid: pid_t, helper: String, supervisedExecutable: String? = nil) {
        lock.withLock {
            expected = ProcessIdentity.lookup(pid)
            self.helper = helper
            self.supervisedExecutable = supervisedExecutable
        }
    }

    private let token: String
    private let answerTimeout: DispatchTimeInterval
    private let lock = NSLock()
    private var running = false
    private var responder: Responder
    private var socketInode: ino_t?

    /// A nil socketPath makes start create a private directory for the socket
    /// and stop remove it.
    init(
        socketPath: String? = nil, lease: RuntimeLease? = nil, interactive: Bool = false, token: String,
        answerTimeout: DispatchTimeInterval,
        responder: @escaping Responder
    ) {
        self.lease = lease
        self.socketPath = lease.map { $0.directory + "/a-" + UUID().uuidString } ?? socketPath ?? ""
        self.interactive = interactive
        self.token = token
        self.answerTimeout = answerTimeout
        self.responder = responder
    }

    private static func makePrivateDirectory() throws -> String {
        var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
        let temporary = confstr(_CS_DARWIN_USER_TEMP_DIR, &bytes, bytes.count) > 0
            ? String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        let base = temporary.hasPrefix("/") && temporary.utf8.count + 16 < 104 ? temporary : "/tmp/"
        var template = (base + (base.hasSuffix("/") ? "" : "/") + "tsa-XXXXXX").utf8CString
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let directory = mkdtemp(buffer.baseAddress) else {
                throw SSHError.unknown(text: "askpass: no private directory")
            }
            return String(cString: directory)
        }
    }

    func start() throws {
        if socketPath.isEmpty {
            let directory = try Self.makePrivateDirectory()
            ownedDirectory = directory
            socketPath = directory + "/a"
        }
        let name = clientPath
        guard name.utf8.count < 104,
            SSHRuntimeValidation.isPrivate((socketPath as NSString).deletingLastPathComponent)
        else { throw SSHError.unknown(text: "Unsafe askpass path") }
        let fd = termos_local_socket()
        guard fd >= 0 else {
            throw SSHError.unknown(text: "askpass: socket failed")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        name.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                _ = strncpy(dst, src, cap - 1)
            }
        }
        let addrLen = socklen_t(
            MemoryLayout<sa_family_t>.size + name.utf8.count + 1)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if let lease {
                    return termos_bind_in_directory(fd, $0, addrLen, lease.directory)
                }
                return bind(fd, $0, addrLen)
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            removeOwnedDirectory()
            throw SSHError.unknown(text: "askpass: bind failed")
        }
        var info = stat()
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
            chmod(socketPath, 0o600) == 0, lstat(socketPath, &info) == 0, listen(fd, 16) == 0
        else {
            Darwin.close(fd)
            unlink(socketPath)
            removeOwnedDirectory()
            throw SSHError.unknown(text: "askpass: listen failed")
        }
        lock.withLock {
            socketInode = info.st_ino
            running = true
        }
        done.enter()
        Thread.detachNewThread { [self] in
            defer {
                Darwin.close(fd)
                done.leave()
            }
            while lock.withLock({ running }) {
                guard waitReadable(fd, ms: 20) else { continue }
                let client = termos_local_accept(fd)
                guard client >= 0 else { continue }
                // A client accepted after stop is closed here, because stop
                // could not see it to shut it down.
                guard lock.withLock({ () -> Bool in
                    guard running else { return false }
                    clientFD = client
                    return true
                }) else {
                    Darwin.close(client)
                    break
                }
                handle(client: client)
                lock.withLock {
                    clientFD = -1
                    pending = nil
                    Darwin.close(client)
                }
            }
        }
    }

    func stop() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard running else { return nil }
            running = false
            responder = { _, _ in nil }
            var info = stat()
            if lstat(socketPath, &info) == 0, info.st_ino == socketInode {
                unlink(socketPath)
            }
            removeOwnedDirectory()
            if clientFD >= 0 { shutdown(clientFD, SHUT_RDWR) }
            return pending
        }
        task?.cancel()
    }

    private func removeOwnedDirectory() {
        if let ownedDirectory { rmdir(ownedDirectory) }
        ownedDirectory = nil
    }

    func finish() async {
        stop()
        await withCheckedContinuation { continuation in
            done.notify(queue: .global()) { continuation.resume() }
        }
    }

    private func handle(client: Int32) {
        guard Self.disableSIGPIPE(client),
            fcntl(client, F_SETFL, O_NONBLOCK) == 0, let peer = peerIdentity(fd: client)
        else { return }
        let deadline = ContinuousClock.now + .seconds(2)
        while lock.withLock({ running && expected == nil }), ContinuousClock.now < deadline {
            usleep(1000)
        }
        var buffer = Data()
        guard peerIsAuthorized(peer),
            let request = readRequest(fd: client, into: &buffer), request.token == token,
            request.kind.isEmpty, buffer.isEmpty
        else { return }
        let answer = lock.withLock { () -> Responder? in
            guard running, !consumed else { return nil }
            consumed = !interactive
            promptStarted = .now
            let result = responder
            if consumed { responder = { _, _ in nil } }
            return result
        }
        guard let answer else { return }
        defer {
            lock.withLock {
                if let promptStarted {
                    promptDuration += promptStarted.duration(to: .now)
                }
                promptStarted = nil
            }
        }
        let box = AnswerBox()
        defer { box.close() }
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            let value = await answer(request.kind, request.text)
            if !Task.isCancelled { box.set(value) }
            semaphore.signal()
        }
        guard lock.withLock({
            guard running else { return false }
            pending = task
            return true
        }) else {
            task.cancel()
            return
        }
        let end = DispatchTime.now() + answerTimeout
        while lock.withLock({ running }), DispatchTime.now() < end {
            if semaphore.wait(timeout: .now() + .milliseconds(20)) == .success {
                guard lock.withLock({ running }), peerIsAuthorized(peer) else { break }
                let answer = box.take()
                if let answer {
                    // OpenSSH reads up to 1023 bytes and truncates at a line break.
                    guard answer.utf8.count <= 1023, !answer.utf8.contains(0),
                        !answer.contains(where: { $0.isNewline })
                    else {
                        writeAll(fd: client, AskPassFraming.formatAnswer(nil))
                        return
                    }
                }
                writeAll(fd: client, AskPassFraming.formatAnswer(answer))
                return
            }
        }
        task.cancel()
        lock.withLock { if running { timedOut = true } }
        stop()
    }

    /// A peer that vanished mid-answer reports EPIPE instead of killing us.
    private static func disableSIGPIPE(_ fd: Int32) -> Bool {
        var off: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &off, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private func peerIdentity(fd: Int32) -> ProcessIdentity? {
        var uid = uid_t.max
        var gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            return nil
        }
        return peerPid(fd: fd).flatMap(ProcessIdentity.lookup)
    }

    private func peerIsAuthorized(_ identity: ProcessIdentity) -> Bool {
        let (expected, helper, executable) = lock.withLock {
            (self.expected, self.helper, supervisedExecutable)
        }
        guard let expected, let helper,
            ProcessIdentity.lookup(expected.pid) == expected,
            ProcessIdentity.lookup(identity.pid) == identity,
            termos_executable_matches(identity.pid, helper) != 0
        else { return false }
        if let executable {
            guard let parent = ProcessIdentity.lookup(identity.parent), parent.parent == expected.pid
            else { return false }
            return termos_executable_matches(parent.pid, executable) != 0
                && ProcessIdentity.lookup(parent.pid) == parent
        }
        return identity.parent == expected.pid
    }

    private func peerPid(fd: Int32) -> pid_t? {
        var pid = pid_t(0)
        var length = socklen_t(MemoryLayout<pid_t>.size)
        let result = withUnsafeMutablePointer(to: &pid) { ptr in
            getsockopt(
                fd, SOL_LOCAL, LOCAL_PEERPID, ptr,
                &length)
        }
        guard result == 0, pid > 0 else { return nil }
        return pid
    }

    private func readRequest(fd: Int32, into buffer: inout Data) -> (
        kind: String, text: String, token: String
    )? {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline, lock.withLock({ running }) {
            if let parsed = AskPassFraming.parseRequest(buffer) {
                buffer = parsed.rest
                return (parsed.request.kind, parsed.request.text, parsed.token)
            }
            if buffer.count > AskPassFraming.maxBodyBytes + 1024 { return nil }
            if let stated = AskPassFraming.statedLength(buffer),
                stated < 0 || stated > AskPassFraming.maxBodyBytes
            {
                return nil
            }
            guard waitReadable(fd, ms: 50) else { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = chunk.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!, 4096)
            }
            if count == 0 { return nil }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            buffer.append(contentsOf: chunk[..<count])
        }
        return nil
    }

    private func waitReadable(_ fd: Int32, ms: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&pfd, 1, ms)
        return result > 0 && (pfd.revents & Int16(POLLIN)) != 0
    }

    private func writeAll(fd: Int32, _ data: Data) {
        var off = 0
        let bytes = [UInt8](data)
        let end = ContinuousClock.now + .seconds(5)
        while off < bytes.count, ContinuousClock.now < end, lock.withLock({ running }) {
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, 50) > 0 else { continue }
            let count = bytes.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress! + off, bytes.count - off)
            }
            if count <= 0 {
                if errno == EINTR { continue }
                return
            }
            off += count
        }
    }
}

private final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: String?
    private var closed = false
    func set(_ answer: String?) {
        lock.withLock {
            if !closed { self.answer = answer }
        }
    }

    func take() -> String? {
        lock.withLock {
            defer { answer = nil }
            return answer
        }
    }

    func close() {
        lock.withLock {
            closed = true
            answer = nil
        }
    }
}
