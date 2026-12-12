import Foundation

struct AskPassExchange: Sendable {
    var kind: String
    var text: String
    var answer: String
}

final class AskPassServer: @unchecked Sendable {
    typealias Responder = @Sendable (String, String) -> String?

    let socketPath: String
    private let tag: String
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var responder: Responder
    private var exchanges: [AskPassExchange] = []
    private var thread: Thread?

    init(socketPath: String, tag: String, responder: @escaping Responder) {
        self.socketPath = socketPath
        self.tag = tag
        self.responder = responder
    }

    var recordedExchanges: [AskPassExchange] {
        lock.withLock { exchanges }
    }

    func updateResponder(_ responder: @escaping Responder) {
        lock.withLock { self.responder = responder }
    }

    func start() throws {
        unlink(socketPath)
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
            handle(client: client)
        }
    }

    private func handle(client: Int32) {
        defer { Darwin.close(client) }
        SSHDebugLog.log("askpass-accept", tag: tag)
        var buffer = Data()
        guard let kindData = readLine(fd: client, into: &buffer) else { return }
        let kind = String(data: kindData, encoding: .utf8) ?? ""
        var lines: [String] = []
        while let line = readLine(fd: client, into: &buffer) {
            let text = String(data: line, encoding: .utf8) ?? ""
            if text == "." { break }
            lines.append(text)
        }
        let prompt = lines.joined(separator: "\n")
        let answer = lock.withLock { responder }(kind, prompt) ?? ""
        lock.withLock {
            exchanges.append(AskPassExchange(kind: kind, text: prompt, answer: answer))
        }
        writeAll(fd: client, Data((answer + "\n").utf8))
    }

    private func waitReadable(_ fd: Int32, ms: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&pfd, 1, ms)
        return result > 0 && (pfd.revents & Int16(POLLIN)) != 0
    }

    private func readLine(fd: Int32, into buffer: inout Data) -> Data? {
        let deadline = Date().addingTimeInterval(30)
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                var line = buffer[..<end]
                buffer = buffer[buffer.index(after: end)...]
                if line.last == 0x0D { line = line.dropLast() }
                return Data(line)
            }
            if Date() > deadline { return nil }
            guard waitReadable(fd, ms: 500) else { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = chunk.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!, 4096)
            }
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[..<count])
            if buffer.count > 1_000_000 { return nil }
        }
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
