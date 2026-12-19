import Foundation
import TermosSSH

/// An SFTP version 3 server over an in-memory tree. Each `session()` is one sftp
/// subsystem channel; sessions share the tree, so a reconnected transfer finds the
/// partial files of the one before.
final class FakeSFTPServer: @unchecked Sendable {
    enum Kind {
        case file(Data)
        case directory
        case symlink(String)
    }

    struct Node {
        var kind: Kind
        var mode: UInt32
        var mtime: UInt32 = 1_700_000_000

        var size: UInt64 {
            if case .file(let data) = kind { return UInt64(data.count) }
            return 0
        }

        var typeBits: UInt32 {
            switch kind {
            case .file: 0o100000
            case .directory: 0o040000
            case .symlink: 0o120000
            }
        }
    }

    private let lock = NSRecursiveLock()
    private var nodes: [String: Node] = ["/": Node(kind: .directory, mode: 0o755)]
    private var dataBytes = 0
    private var dropAt: Int?
    private(set) var sessions: [FakeSFTPSession] = []
    let home = "/home/tester"

    /// Directories where nothing may be created, renamed or removed.
    var readOnly: Set<String> {
        get { lock.withLock { _readOnly } }
        set { lock.withLock { _readOnly = newValue } }
    }
    private var _readOnly: Set<String> = []

    /// Delay of every WRITE and READ request, to make a transfer slow enough to stop.
    var dataDelay: Duration? {
        get { lock.withLock { _dataDelay } }
        set { lock.withLock { _dataDelay = newValue } }
    }
    private var _dataDelay: Duration?

    /// Called with the path after a directory is made. Runs under the server lock.
    var onMakeDirectory: ((String) -> Void)? {
        get { lock.withLock { _onMakeDirectory } }
        set { lock.withLock { _onMakeDirectory = newValue } }
    }
    private var _onMakeDirectory: ((String) -> Void)?

    /// Called with the path before an lstat, stat or readlink reply. Runs under the server lock.
    var onLookup: ((String) -> Void)? {
        get { lock.withLock { _onLookup } }
        set { lock.withLock { _onLookup = newValue } }
    }
    private var _onLookup: ((String) -> Void)?

    /// WRITE and READ requests at this offset or past it get no reply, so a transfer stops there.
    var stallDataFrom: Int? {
        get { lock.withLock { _stallDataFrom } }
        set { lock.withLock { _stallDataFrom = newValue } }
    }
    private var _stallDataFrom: Int?

    /// Request types that are never answered, as of a server that hangs.
    var unanswered: Set<UInt8> {
        get { lock.withLock { _unanswered } }
        set { lock.withLock { _unanswered = newValue } }
    }
    private var _unanswered: Set<UInt8> = []

    /// Requests whose first path starts with this prefix fail with the status.
    var failing: (prefix: String, status: UInt32)? {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }
    private var _failing: (prefix: String, status: UInt32)?

    init() {
        setDirectory("/home")
        setDirectory(home)
    }

    func setDirectory(_ path: String, mode: UInt32 = 0o755) {
        lock.withLock { nodes[Self.normalize(path)] = Node(kind: .directory, mode: mode) }
    }

    func setFile(_ path: String, _ data: Data, mode: UInt32 = 0o644) {
        lock.withLock { nodes[Self.normalize(path)] = Node(kind: .file(data), mode: mode) }
    }

    func setSymlink(_ path: String, to target: String) {
        lock.withLock { nodes[Self.normalize(path)] = Node(kind: .symlink(target), mode: 0o777) }
    }

    func node(_ path: String) -> Node? { lock.withLock { nodes[Self.normalize(path)] } }

    func data(_ path: String) -> Data? {
        guard case .file(let data)? = node(path)?.kind else { return nil }
        return data
    }

    func children(of path: String) -> [String] {
        lock.withLock { childNames(Self.normalize(path)) }
    }

    /// Every path below `path`.
    func allPaths(under path: String) -> [String] {
        let base = Self.normalize(path)
        return lock.withLock { nodes.keys.filter { $0.hasPrefix(base + "/") }.sorted() }
    }

    /// Ends the session that carries data once `bytes` more bytes of file data moved.
    func drop(afterDataBytes bytes: Int) {
        lock.withLock { dropAt = dataBytes + bytes }
    }

    func session() -> FakeSFTPSession {
        let session = FakeSFTPSession(server: self)
        lock.withLock { sessions.append(session) }
        return session
    }

    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    private func absolute(_ path: String) -> String {
        Self.normalize(path.hasPrefix("/") ? path : home + "/" + path)
    }

    private static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    private func childNames(_ directory: String) -> [String] {
        let prefix = directory == "/" ? "/" : directory + "/"
        return nodes.keys.filter { $0.hasPrefix(prefix) && $0 != directory && !$0.dropFirst(prefix.count).contains("/") }
            .map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    private func resolved(_ path: String, depth: Int = 0) -> String {
        guard depth < 16, case .symlink(let target)? = nodes[path]?.kind else { return path }
        let next = target.hasPrefix("/") ? Self.normalize(target) : Self.normalize(Self.parent(path) + "/" + target)
        return resolved(next, depth: depth + 1)
    }

    // Request handling, called by a session with the server locked.

    private struct OpenHandle {
        var path: String
        var isDirectory: Bool
        var listed = false
    }

    private var handles: [String: OpenHandle] = [:]
    private var nextHandle = 1

    enum Reply {
        case packets([Data])
        case dropSession
    }

    func respond(type: UInt8, id: UInt32, body: inout Reader) -> Reply {
        lock.withLock {
            let reply = handle(type: type, id: id, body: &body)
            if let dropAt, dataBytes >= dropAt {
                self.dropAt = nil
                return .dropSession
            }
            return .packets([reply])
        }
    }

    private func status(_ id: UInt32, _ code: UInt32, _ message: String = "") -> Data {
        var w = Writer(type: 101, id: id)
        w.u32(code)
        w.string(Data(message.utf8))
        w.string(Data())
        return w.packet
    }

    private func attributes(_ node: Node, into w: inout Writer) {
        w.u32(0x1 | 0x4 | 0x8)
        w.u64(node.size)
        w.u32(node.typeBits | node.mode)
        w.u32(node.mtime)
        w.u32(node.mtime)
    }

    private func attrsPacket(_ id: UInt32, _ node: Node) -> Data {
        var w = Writer(type: 105, id: id)
        attributes(node, into: &w)
        return w.packet
    }

    private func newHandle(_ value: OpenHandle) -> Data {
        let name = "h\(nextHandle)"
        nextHandle += 1
        handles[name] = value
        return Data(name.utf8)
    }

    private func handlePacket(_ id: UInt32, _ handle: Data) -> Data {
        var w = Writer(type: 102, id: id)
        w.string(handle)
        return w.packet
    }

    private func canChange(_ directory: String) -> Bool { !_readOnly.contains(directory) }

    private func handle(type: UInt8, id: UInt32, body: inout Reader) -> Data {
        let path: String? = [3, 7, 9, 11, 13, 14, 15, 16, 17, 18, 19].contains(type)
            ? (try? body.peekString()).map { absolute(String(decoding: $0, as: UTF8.self)) } : nil
        if let path, let failing = _failing, path.hasPrefix(failing.prefix) {
            return status(id, failing.status, "Injected failure")
        }
        do {
            switch type {
            case 3:  // open
                let path = absolute(try body.text())
                let flags = try body.u32()
                let attrs = try body.attributes()
                let target = resolved(path)
                if let existing = nodes[target] {
                    if case .directory = existing.kind { return status(id, 4, "Is a directory") }
                    if flags & 0x20 != 0 && flags & 0x8 != 0 { return status(id, 4, "File exists") }
                    if flags & 0x10 != 0 {
                        guard canChange(Self.parent(target)) else { return status(id, 3, "Permission denied") }
                        nodes[target]?.kind = .file(Data())
                    }
                } else {
                    guard flags & 0x8 != 0 else { return status(id, 2, "No such file") }
                    guard case .directory? = nodes[Self.parent(target)]?.kind else { return status(id, 2, "No such file") }
                    guard canChange(Self.parent(target)) else { return status(id, 3, "Permission denied") }
                    nodes[target] = Node(kind: .file(Data()), mode: (attrs.permissions ?? 0o644) & 0o7777)
                }
                return handlePacket(id, newHandle(OpenHandle(path: target, isDirectory: false)))
            case 4:  // close
                let handle = String(decoding: try body.string(), as: UTF8.self)
                handles[handle] = nil
                return status(id, 0)
            case 5:  // read
                let handle = String(decoding: try body.string(), as: UTF8.self)
                let offset = Int(try body.u64())
                let length = Int(try body.u32())
                guard let open = handles[handle], case .file(let data)? = nodes[open.path]?.kind else {
                    return status(id, 4, "Bad handle")
                }
                guard offset < data.count else { return status(id, 1, "EOF") }
                let slice = data[offset..<min(data.count, offset + length)]
                dataBytes += slice.count
                var w = Writer(type: 103, id: id)
                w.string(Data(slice))
                return w.packet
            case 6:  // write
                let handle = String(decoding: try body.string(), as: UTF8.self)
                let offset = Int(try body.u64())
                let bytes = try body.string()
                guard let open = handles[handle], case .file(var data)? = nodes[open.path]?.kind else {
                    return status(id, 4, "Bad handle")
                }
                if data.count < offset + bytes.count { data.append(Data(count: offset + bytes.count - data.count)) }
                data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
                nodes[open.path]?.kind = .file(data)
                dataBytes += bytes.count
                return status(id, 0)
            case 7, 17:  // lstat, stat
                let path = absolute(try body.text())
                _onLookup?(path)
                guard let node = nodes[type == 17 ? resolved(path) : path] else { return status(id, 2, "No such file") }
                return attrsPacket(id, node)
            case 8:  // fstat
                let handle = String(decoding: try body.string(), as: UTF8.self)
                guard let open = handles[handle], let node = nodes[open.path] else { return status(id, 4, "Bad handle") }
                return attrsPacket(id, node)
            case 9, 10:  // setstat, fsetstat
                let target: String?
                if type == 9 {
                    target = resolved(absolute(try body.text()))
                } else {
                    target = handles[String(decoding: try body.string(), as: UTF8.self)]?.path
                }
                let attrs = try body.attributes()
                guard let target, nodes[target] != nil else { return status(id, 2, "No such file") }
                if let permissions = attrs.permissions { nodes[target]?.mode = permissions & 0o7777 }
                if let mtime = attrs.modifiedAt { nodes[target]?.mtime = mtime }
                return status(id, 0)
            case 11:  // opendir
                let path = resolved(absolute(try body.text()))
                guard case .directory? = nodes[path]?.kind else { return status(id, 2, "No such directory") }
                return handlePacket(id, newHandle(OpenHandle(path: path, isDirectory: true)))
            case 12:  // readdir
                let handle = String(decoding: try body.string(), as: UTF8.self)
                guard var open = handles[handle], open.isDirectory else { return status(id, 4, "Bad handle") }
                guard !open.listed else { return status(id, 1, "EOF") }
                open.listed = true
                handles[handle] = open
                let names = [".", ".."] + childNames(open.path)
                var w = Writer(type: 104, id: id)
                w.u32(UInt32(names.count))
                for name in names {
                    w.string(Data(name.utf8))
                    w.string(Data(name.utf8))
                    let full = name == "." || name == ".." ? open.path : (open.path == "/" ? "/" : open.path + "/") + name
                    attributes(nodes[full] ?? Node(kind: .directory, mode: 0o755), into: &w)
                }
                return w.packet
            case 13:  // remove
                let path = absolute(try body.text())
                guard let node = nodes[path] else { return status(id, 2, "No such file") }
                if case .directory = node.kind { return status(id, 4, "Is a directory") }
                guard canChange(Self.parent(path)) else { return status(id, 3, "Permission denied") }
                nodes[path] = nil
                return status(id, 0)
            case 14:  // mkdir
                let path = absolute(try body.text())
                let attrs = try body.attributes()
                guard nodes[path] == nil else { return status(id, 4, "File exists") }
                guard case .directory? = nodes[Self.parent(path)]?.kind else { return status(id, 2, "No such file") }
                guard canChange(Self.parent(path)) else { return status(id, 3, "Permission denied") }
                nodes[path] = Node(kind: .directory, mode: (attrs.permissions ?? 0o755) & 0o7777)
                _onMakeDirectory?(path)
                return status(id, 0)
            case 15:  // rmdir
                let path = absolute(try body.text())
                guard case .directory? = nodes[path]?.kind else { return status(id, 2, "No such directory") }
                guard childNames(path).isEmpty else { return status(id, 4, "Directory not empty") }
                guard canChange(Self.parent(path)) else { return status(id, 3, "Permission denied") }
                nodes[path] = nil
                return status(id, 0)
            case 16:  // realpath
                let path = absolute(try body.text())
                var w = Writer(type: 104, id: id)
                w.u32(1)
                w.string(Data(path.utf8))
                w.string(Data())
                w.u32(0)
                return w.packet
            case 18:  // rename, without replacing
                let from = absolute(try body.text())
                let to = absolute(try body.text())
                return rename(id, from, to, replacing: false)
            case 19:  // readlink
                let path = absolute(try body.text())
                _onLookup?(path)
                guard case .symlink(let target)? = nodes[path]?.kind else { return status(id, 4, "Not a link") }
                var w = Writer(type: 104, id: id)
                w.u32(1)
                w.string(Data(target.utf8))
                w.string(Data())
                w.u32(0)
                return w.packet
            case 20:  // symlink: target first, as OpenSSH reads it
                let target = try body.text()
                let link = absolute(try body.text())
                guard nodes[link] == nil else { return status(id, 4, "File exists") }
                guard canChange(Self.parent(link)) else { return status(id, 3, "Permission denied") }
                nodes[link] = Node(kind: .symlink(target), mode: 0o777)
                return status(id, 0)
            case 200:
                let name = try body.text()
                guard name == "posix-rename@openssh.com" else { return status(id, 8, "Unsupported") }
                let from = absolute(try body.text())
                let to = absolute(try body.text())
                return rename(id, from, to, replacing: true)
            default:
                return status(id, 8, "Unsupported")
            }
        } catch {
            return status(id, 5, "Bad message")
        }
    }

    private func rename(_ id: UInt32, _ from: String, _ to: String, replacing: Bool) -> Data {
        guard let node = nodes[from] else { return status(id, 2, "No such file") }
        guard canChange(Self.parent(from)), canChange(Self.parent(to)) else { return status(id, 3, "Permission denied") }
        if let existing = nodes[to] {
            guard replacing else { return status(id, 4, "File exists") }
            if case .directory = existing.kind { return status(id, 4, "Is a directory") }
        }
        nodes[to] = node
        nodes[from] = nil
        if case .directory = node.kind {
            for key in nodes.keys where key.hasPrefix(from + "/") {
                nodes[to + key.dropFirst(from.count)] = nodes[key]
                nodes[key] = nil
            }
        }
        return status(id, 0)
    }

    struct Reader {
        var data: Data
        var offset: Int

        init(_ data: Data) {
            self.data = data
            offset = data.startIndex
        }

        mutating func u32() throws -> UInt32 {
            guard offset + 4 <= data.endIndex else { throw FakeSFTPError.short }
            defer { offset += 4 }
            return data[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }

        mutating func u64() throws -> UInt64 {
            UInt64(try u32()) << 32 | UInt64(try u32())
        }

        mutating func string() throws -> Data {
            let count = Int(try u32())
            guard offset + count <= data.endIndex else { throw FakeSFTPError.short }
            defer { offset += count }
            return Data(data[offset..<offset + count])
        }

        mutating func text() throws -> String { String(decoding: try string(), as: UTF8.self) }

        func peekString() throws -> Data {
            var copy = self
            return try copy.string()
        }

        mutating func attributes() throws -> (permissions: UInt32?, modifiedAt: UInt32?) {
            let flags = try u32()
            if flags & 0x1 != 0 { _ = try u64() }
            if flags & 0x2 != 0 {
                _ = try u32()
                _ = try u32()
            }
            let permissions = flags & 0x4 != 0 ? try u32() : nil
            var modified: UInt32?
            if flags & 0x8 != 0 {
                _ = try u32()
                modified = try u32()
            }
            return (permissions, modified)
        }
    }

    struct Writer {
        var body = Data()

        init(type: UInt8, id: UInt32?) {
            body.append(type)
            if let id { u32(id) }
        }

        mutating func u32(_ value: UInt32) {
            body.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
        }

        mutating func u64(_ value: UInt64) {
            u32(UInt32(value >> 32))
            u32(UInt32(value & 0xFFFF_FFFF))
        }

        mutating func string(_ value: Data) {
            u32(UInt32(value.count))
            body.append(value)
        }

        var packet: Data {
            var framed = Data()
            let count = UInt32(body.count)
            framed.append(contentsOf: [UInt8(count >> 24), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)])
            framed.append(body)
            return framed
        }
    }
}

enum FakeSFTPError: Error {
    case short
}

/// One sftp subsystem channel of a `FakeSFTPServer`.
final class FakeSFTPSession: SSHSubsystemChannel, @unchecked Sendable {
    private let server: FakeSFTPServer
    private let lock = NSLock()
    private var inbound = Data()
    private var outbound: [Data] = []
    private var waiter: CheckedContinuation<Data?, any Error>?
    private var ended = false
    let closed = Locked(false)

    init(server: FakeSFTPServer) {
        self.server = server
    }

    /// Ends the channel as a dropped connection does.
    func drop() {
        let waiter = lock.withLock {
            ended = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(returning: nil)
    }

    var isEnded: Bool { lock.withLock { ended } }

    func read() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Data?? = lock.withLock {
                if !outbound.isEmpty { return .some(outbound.removeFirst()) }
                if ended { return .some(nil) }
                waiter = continuation
                return .none
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func write(_ data: Data) async throws {
        guard !isEnded else { throw SSHError.connectionLost }
        let packets: [(UInt8, UInt32?, Data)] = lock.withLock {
            inbound.append(data)
            var result: [(UInt8, UInt32?, Data)] = []
            while inbound.count >= 4 {
                let start = inbound.startIndex
                let length = Int(inbound[start..<start + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
                guard inbound.count >= 4 + length else { break }
                let packet = Data(inbound[(start + 4)..<(start + 4 + length)])
                inbound = Data(inbound[(start + 4 + length)...])
                let type = packet[packet.startIndex]
                if type == 1 {
                    result.append((type, nil, Data()))
                } else {
                    var reader = FakeSFTPServer.Reader(Data(packet.dropFirst()))
                    let id = (try? reader.u32()) ?? 0
                    result.append((type, id, Data(packet.dropFirst(5))))
                }
            }
            return result
        }
        for (type, id, body) in packets {
            if type == 1 {
                var w = FakeSFTPServer.Writer(type: 2, id: nil)
                w.u32(3)
                w.string(Data("posix-rename@openssh.com".utf8))
                w.string(Data("1".utf8))
                deliver(w.packet)
                continue
            }
            if (type == 5 || type == 6), let delay = server.dataDelay { try? await Task.sleep(for: delay) }
            guard !isEnded else { throw SSHError.connectionLost }
            if (type == 5 || type == 6), let limit = server.stallDataFrom {
                var peek = FakeSFTPServer.Reader(body)
                if (try? peek.string()) != nil, let offset = try? peek.u64(), offset >= limit { continue }
            }
            if server.unanswered.contains(type) { continue }
            var reader = FakeSFTPServer.Reader(body)
            switch server.respond(type: type, id: id ?? 0, body: &reader) {
            case .packets(let replies):
                for reply in replies { deliver(reply) }
            case .dropSession:
                drop()
                throw SSHError.connectionLost
            }
        }
    }

    private func deliver(_ packet: Data) {
        let waiter: CheckedContinuation<Data?, any Error>? = lock.withLock {
            if let waiter = self.waiter {
                self.waiter = nil
                return waiter
            }
            outbound.append(packet)
            return nil
        }
        waiter?.resume(returning: packet)
    }

    func diagnostics() async -> Data { Data() }

    func close() async {
        closed.set(true)
        drop()
    }
}
