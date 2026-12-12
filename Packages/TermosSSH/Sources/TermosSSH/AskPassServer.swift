import Foundation

struct AskPassExchange: Sendable {
    var kind: String
    var text: String
}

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

    let socketPath: String
    let tag: String
    private let token: String
    private let answerTimeout: DispatchTimeInterval
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var responder: Responder
    private var exchanges: [AskPassExchange] = []
    private var thread: Thread?

    init(
        socketPath: String, tag: String, token: String, answerTimeout: DispatchTimeInterval,
        responder: @escaping Responder
    ) {
        self.socketPath = socketPath
        self.tag = tag
        self.token = token
        self.answerTimeout = answerTimeout
        self.responder = responder
    }

    var recordedExchanges: [AskPassExchange] {
        lock.withLock { exchanges }
    }

    func start() throws {
        try SSHRuntimeValidation.prepareSocketDirectory(
            (socketPath as NSString).deletingLastPathComponent)
        if FileManager.default.fileExists(atPath: socketPath) {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: socketPath, isDirectory: &isDirectory)
            if !exists {
                throw SSHError.unknown(text: "askpass socket vanished")
            }
            if isDirectory.boolValue {
                throw SSHError.unknown(text: "askpass socket path is a directory: \(socketPath)")
            }
            var statInfo = stat()
            guard lstat(socketPath, &statInfo) == 0 else {
                throw SSHError.unknown(text: "cannot inspect askpass socket path")
            }
            if statInfo.st_mode & S_IFMT != S_IFSOCK && statInfo.st_mode & S_IFMT != S_IFREG {
                throw SSHError.unknown(text: "askpass socket path is not a socket: \(socketPath)")
            }
            try? FileManager.default.removeItem(atPath: socketPath)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHError.unknown(text: "askpass: socket failed")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        socketPath.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                _ = strncpy(dst, src, cap - 1)
            }
        }
        let addrLen = socklen_t(
            MemoryLayout<sa_family_t>.size + socketPath.utf8.count + 1)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, addrLen)
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw SSHError.unknown(text: "askpass: bind failed")
        }
        guard listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw SSHError.unknown(text: "askpass: listen failed")
        }
        Self.markCloseOnExec(fd)
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: socketPath)
        } catch {
            Darwin.close(fd)
            unlink(socketPath)
            throw SSHError.unknown(text: "askpass: cannot restrict socket permissions")
        }
        lock.withLock {
            listenFD = fd
            running = true
        }
        SSHDebugLog.log("askpass-listen \(socketPath)", tag: tag)
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "termos-askpass-server"
        thread.start()
        lock.withLock { self.thread = thread }
    }

    func stop() {
        SSHDebugLog.log("askpass-stop", tag: tag)
        lock.withLock { running = false }
        let fd = lock.withLock { listenFD }
        if fd >= 0 {
            Darwin.close(fd)
            lock.withLock { listenFD = -1 }
        }
        unlink(socketPath)
    }

    private func acceptLoop() {
        while lock.withLock({ running }) {
            let fd = lock.withLock { listenFD }
            guard fd >= 0, waitReadable(fd, ms: 200) else { continue }
            var peer = sockaddr()
            var peerLen = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(fd, &peer, &peerLen)
            if client < 0 { continue }
            Thread.detachNewThread { [weak self] in
                self?.handle(client: client)
            }
        }
    }

    private func handle(client: Int32) {
        defer { Darwin.close(client) }
        SSHDebugLog.log("askpass-accept", tag: tag)
        guard peerIsUs(fd: client) else { return }
        Self.markCloseOnExec(client)
        Self.disableSIGPIPE(client)
        var buffer = Data()
        guard let request = readRequest(fd: client, into: &buffer) else { return }
        guard request.token == token else { return }
        let answer = lock.withLock { responder }
        let box = AnswerBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            let response = await answer(request.kind, request.text)
            box.set(response)
            semaphore.signal()
        }
        // Bounded so a stuck responder cannot occupy the handler past the
        // prompt deadline; stop() closes the socket but cannot unblock this
        // wait, so the bound is the backstop.
        if semaphore.wait(timeout: .now() + answerTimeout) == .timedOut {
            writeAll(fd: client, AskPassFraming.formatAnswer(nil))
            return
        }
        lock.withLock {
            exchanges.append(AskPassExchange(kind: request.kind, text: request.text))
        }
        writeAll(fd: client, AskPassFraming.formatAnswer(box.take()))
    }

    /// Spawned ssh children must not inherit our sockets.
    private static func markCloseOnExec(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    /// A peer that vanished mid-answer reports EPIPE instead of killing us.
    private static func disableSIGPIPE(_ fd: Int32) {
        var off: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &off, socklen_t(MemoryLayout<Int32>.size))
    }

    private func peerIsUs(fd: Int32) -> Bool {
        var uid = uid_t.max
        var gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            return false
        }
        guard let peerPid = peerPid(fd: fd) else {
            return true
        }
        switch peerDescendsFromUs(peerPid) {
        case true:
            return true
        case false:
            return false
        case nil:
            return true
        }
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

    private func peerDescendsFromUs(_ peerPid: pid_t) -> Bool? {
        var current = peerPid
        let own = getpid()
        for _ in 0..<64 {
            if current == own { return true }
            if current <= 1 { return false }
            guard let parent = parentPid(of: current) else { return nil }
            if parent == current { return nil }
            current = parent
        }
        return nil
    }

    private func parentPid(of pid: pid_t) -> pid_t? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.size
        let result = mib.withUnsafeMutableBufferPointer { mibPtr in
            withUnsafeMutablePointer(to: &info) { infoPtr in
                sysctl(
                    mibPtr.baseAddress, 4, infoPtr, &length, nil, 0)
            }
        }
        guard result == 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private func readRequest(fd: Int32, into buffer: inout Data) -> (kind: String, text: String, token: String)? {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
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
            guard waitReadable(fd, ms: 500) else { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = chunk.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!, 4096)
            }
            if count == 0 { return nil }
            if count < 0 {
                if errno == EINTR { continue }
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
        while off < bytes.count {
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
    private var decided = false

    func set(_ answer: String?) {
        lock.withLock {
            if !decided {
                decided = true
                self.answer = answer
            }
        }
    }

    func take() -> String? {
        lock.withLock { decided ? answer : nil }
    }

    var isDecided: Bool {
        lock.withLock { decided }
    }
}
