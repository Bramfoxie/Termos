import Foundation
import Testing

@testable import TermosSFTP

/// In-memory SFTP server that is also the client's channel. Tests script
/// hostile behaviour through intercept and read what the client did through
/// the counters. Waiting uses waitUntil, which resumes on state changes.
final class MemoryServer: SFTPChannel, @unchecked Sendable {
    enum Kind {
        case file(Data)
        case generated(UInt64)
        case directory
        case symlink(SFTPPath)
    }

    struct Entry {
        var kind: Kind
        var mode: UInt32
        var mtime: UInt32 = 1_600_000_000

        var size: UInt64 {
            switch kind {
            case .file(let data): return UInt64(data.count)
            case .generated(let size): return size
            default: return 0
            }
        }

        var permissions: UInt32 {
            switch kind {
            case .file, .generated: return 0o100000 | mode
            case .directory: return 0o040000 | mode
            case .symlink: return 0o120000 | mode
            }
        }
    }

    enum Reaction {
        case handle
        case handleWithoutReply
        case drop
        case hold
        case reply([Data])
        case disconnect
    }

    struct Request {
        var type: UInt8
        var id: UInt32
        var body: Data
        var firstPath: SFTPPath?
    }

    struct ListedEntry {
        var name: SFTPPath
        var attributes: SFTPAttributes
    }

    private struct OpenHandle {
        var path: SFTPPath
        var isDirectory: Bool
        var listed = 0
    }

    private let lock = NSRecursiveLock()
    private var inbound = Data()
    private var parser = SFTPPacketParser()
    private var outbound = Data()
    private var parked: CheckedContinuation<Data?, Error>?
    private var closed = false
    private struct ConditionWaiter {
        var id: UInt64
        var predicate: @Sendable (MemoryServer) -> Bool
        var continuation: CheckedContinuation<Void, Never>
        var timer: Task<Void, Never>
    }

    private var conditionWaiters: [ConditionWaiter] = []
    private var conditionCounter: UInt64 = 0
    private var held: [Request] = []
    private var handles: [UInt32: OpenHandle] = [:]
    private var nextHandle: UInt32 = 1
    private var concurrentWrites = 0
    private var blocksWrites = false
    private var blockedWrites: [CheckedContinuation<Void, Never>] = []

    var nodes: [SFTPPath: Entry] = ["/": Entry(kind: .directory, mode: 0o755)]
    var listingOverrides: [SFTPPath: [ListedEntry]] = [:]
    var extensions: [String: String] = [
        "posix-rename@openssh.com": "1", "fsync@openssh.com": "1", "statvfs@openssh.com": "2",
        "limits@openssh.com": "1", "expand-path@openssh.com": "1", "hardlink@openssh.com": "1",
        "copy-data": "1",
    ]
    var limitValues: [UInt64] = [262_144, 65_536, 65_536, 1024]
    var intercept: (@Sendable (Request, MemoryServer) -> Reaction)?
    var readdirBatch = 100
    var maxReadChunk = Int.max
    var creationMask: UInt32 = 0
    var maxReadLength = Int.max
    var chunkSize = Int.max

    private(set) var opens = 0
    private(set) var closes = 0
    private(set) var opendirs = 0
    private(set) var readdirs = 0
    private(set) var reads = 0
    private(set) var writeRequests: [(path: SFTPPath, offset: UInt64, count: Int)] = []
    private(set) var requestTypes: [UInt8] = []
    private(set) var requestLog: [Request] = []
    private var lastBodies: [UInt8: Data] = [:]
    private(set) var channelWrites = 0
    private(set) var maxConcurrentChannelWrites = 0
    private(set) var channelClosed = false
    var simulateSlowChannelWrite = false
    var answersInit = true
    private(set) var peakHeld = 0

    var openHandleCount: Int { lock.withLock { handles.count } }
    var openFileHandleCount: Int { lock.withLock { handles.values.filter { !$0.isDirectory }.count } }
    var openDirectoryHandleCount: Int { lock.withLock { handles.values.filter { $0.isDirectory }.count } }
    var heldCount: Int { lock.withLock { held.count } }
    var blockedWriteCount: Int { lock.withLock { blockedWrites.count } }

    func lastBody(ofType type: UInt8) -> Data? {
        lock.withLock { lastBodies[type] }
    }

    func configure(_ body: (MemoryServer) -> Void) {
        lock.withLock { body(self) }
    }

    func setFile(_ path: String, _ data: Data, mode: UInt32 = 0o644) {
        lock.withLock { nodes[SFTPPath(path)] = Entry(kind: .file(data), mode: mode) }
    }

    func setGenerated(_ path: String, size: UInt64) {
        lock.withLock { nodes[SFTPPath(path)] = Entry(kind: .generated(size), mode: 0o644) }
    }

    func setDirectory(_ path: String, mode: UInt32 = 0o755) {
        lock.withLock { nodes[SFTPPath(path)] = Entry(kind: .directory, mode: mode) }
    }

    func setSymlink(_ path: String, target: String) {
        lock.withLock { nodes[SFTPPath(path)] = Entry(kind: .symlink(SFTPPath(target)), mode: 0o777) }
    }

    func fileData(_ path: String) -> Data? {
        lock.withLock {
            if case .file(let data)? = nodes[SFTPPath(path)]?.kind {
                return data
            }
            return nil
        }
    }

    func entry(_ path: String) -> Entry? {
        lock.withLock { nodes[SFTPPath(path)] }
    }

    static func pattern(_ offset: UInt64) -> UInt8 {
        UInt8(truncatingIfNeeded: offset &* 7 &+ 13)
    }

    // MARK: waiting

    /// Returns when the predicate holds. A condition that never comes true is
    /// recorded as a test failure after the timeout, and the wait ends.
    func waitUntil(
        timeout: Duration = .seconds(30),
        sourceLocation: SourceLocation = #_sourceLocation,
        _ predicate: @escaping @Sendable (MemoryServer) -> Bool
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if predicate(self) {
                lock.unlock()
                continuation.resume()
            } else {
                conditionCounter += 1
                let id = conditionCounter
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let expired = self.expireWaiter(id) else {
                        return
                    }
                    Issue.record("waitUntil timed out after \(timeout)", sourceLocation: sourceLocation)
                    expired.resume()
                }
                conditionWaiters.append(
                    ConditionWaiter(id: id, predicate: predicate, continuation: continuation, timer: timer)
                )
                lock.unlock()
            }
        }
    }

    private func expireWaiter(_ id: UInt64) -> CheckedContinuation<Void, Never>? {
        lock.withLock {
            guard let index = conditionWaiters.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            return conditionWaiters.remove(at: index).continuation
        }
    }

    private func notifyLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        conditionWaiters.removeAll { waiter in
            if waiter.predicate(self) {
                waiter.timer.cancel()
                ready.append(waiter.continuation)
                return true
            }
            return false
        }
        return ready
    }

    // MARK: channel

    func read() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                lock.lock()
                if !outbound.isEmpty {
                    let chunk = takeChunkLocked()
                    lock.unlock()
                    continuation.resume(returning: chunk)
                } else if closed {
                    lock.unlock()
                    continuation.resume(returning: nil)
                } else if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    parked = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            let waiting: CheckedContinuation<Data?, Error>? = lock.withLock {
                let waiting = parked
                parked = nil
                return waiting
            }
            waiting?.resume(throwing: CancellationError())
        }
    }

    /// Makes channel writes wait before the server sees their bytes, as a
    /// full pipe does, until releaseWrites or close.
    func blockWrites() {
        lock.withLock { blocksWrites = true }
    }

    func releaseWrites() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            blocksWrites = false
            let taken = blockedWrites
            blockedWrites = []
            return taken
        }
        waiting.forEach { $0.resume() }
    }

    private func waitWhileBlocked() async {
        var ready: [CheckedContinuation<Void, Never>] = []
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if blocksWrites, !closed {
                blockedWrites.append(continuation)
                ready = notifyLocked()
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
            ready.forEach { $0.resume() }
        }
    }

    func write(_ data: Data) async throws {
        let slow = lock.withLock { () -> Bool in
            channelWrites += 1
            concurrentWrites += 1
            maxConcurrentChannelWrites = max(maxConcurrentChannelWrites, concurrentWrites)
            return simulateSlowChannelWrite
        }
        if slow {
            for _ in 0..<5 {
                await Task.yield()
            }
        }
        await waitWhileBlocked()
        let (waiting, chunk, ready, isClosed): (
            CheckedContinuation<Data?, Error>?, Data?, [CheckedContinuation<Void, Never>], Bool
        ) = lock.withLock {
            concurrentWrites -= 1
            if closed {
                return (nil, nil, [], true)
            }
            inbound.append(data)
            parser.append(inbound)
            inbound = Data()
            while let packet = try? parser.nextPacket() {
                process(packet: packet)
            }
            var chunk: Data?
            var waiting: CheckedContinuation<Data?, Error>?
            if !outbound.isEmpty, let parkedReader = parked {
                parked = nil
                waiting = parkedReader
                chunk = takeChunkLocked()
            }
            return (waiting, chunk, notifyLocked(), false)
        }
        if isClosed {
            throw SFTPError.closed
        }
        waiting?.resume(returning: chunk)
        for continuation in ready {
            continuation.resume()
        }
    }

    func close() async {
        let (waiting, ready, blocked): (
            CheckedContinuation<Data?, Error>?, [CheckedContinuation<Void, Never>],
            [CheckedContinuation<Void, Never>]
        ) = lock.withLock {
            closed = true
            channelClosed = true
            let waiting = parked
            parked = nil
            let blocked = blockedWrites
            blockedWrites = []
            return (waiting, notifyLocked(), blocked)
        }
        blocked.forEach { $0.resume() }
        waiting?.resume(returning: nil)
        for continuation in ready {
            continuation.resume()
        }
    }

    /// Ends the stream from the server side.
    func disconnect() {
        let (waiting, ready): (CheckedContinuation<Data?, Error>?, [CheckedContinuation<Void, Never>]) =
            lock.withLock {
                closed = true
                let waiting = parked
                parked = nil
                return (waiting, notifyLocked())
            }
        waiting?.resume(returning: nil)
        for continuation in ready {
            continuation.resume()
        }
    }

    /// Delivers bytes to the client as if the server had sent them.
    func inject(_ data: Data) {
        let (waiting, chunk): (CheckedContinuation<Data?, Error>?, Data?) = lock.withLock {
            outbound.append(data)
            if let reader = parked {
                parked = nil
                return (reader, takeChunkLocked())
            }
            return (nil, nil)
        }
        waiting?.resume(returning: chunk)
    }

    /// Answers every held request with its default reply.
    @discardableResult
    func releaseHeld(reversed: Bool = false) -> Int {
        let (replies, count): (Data, Int) = lock.withLock {
            let requests = reversed ? held.reversed() : held
            held = []
            var out = Data()
            let before = outbound
            outbound = Data()
            for request in requests {
                respond(to: request)
            }
            out = outbound
            outbound = before
            return (out, requests.count)
        }
        inject(replies)
        return count
    }

    private func takeChunkLocked() -> Data {
        let count = min(chunkSize, outbound.count)
        let chunk = Data(outbound.prefix(count))
        outbound = Data(outbound.dropFirst(count))
        return chunk
    }

    // MARK: protocol

    private func send(_ body: Data) {
        var packet = Data()
        let length = UInt32(body.count)
        packet.append(contentsOf: [
            UInt8(length >> 24 & 0xff), UInt8(length >> 16 & 0xff),
            UInt8(length >> 8 & 0xff), UInt8(length & 0xff),
        ])
        packet.append(body)
        outbound.append(packet)
    }

    private func status(_ id: UInt32, _ code: SFTPStatus, _ message: String = "") {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.status.rawValue)
        writer.writeUInt32(id)
        writer.writeUInt32(code.rawValue)
        writer.writeString(message.isEmpty ? (code == .ok ? "Success" : "Failure") : message)
        writer.writeString("")
        send(writer.data)
    }

    func statusPacket(_ id: UInt32, _ code: SFTPStatus, _ message: String = "") -> Data {
        let saved = outbound
        outbound = Data()
        status(id, code, message)
        let packet = outbound
        outbound = saved
        return packet
    }

    func dataPacket(_ id: UInt32, _ data: Data) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.data.rawValue)
        writer.writeUInt32(id)
        writer.writeBytes(data)
        return framedPacket(writer.data)
    }

    func attributesPacket(_ id: UInt32, _ attributes: SFTPAttributes) -> Data {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.attrs.rawValue)
        writer.writeUInt32(id)
        writer.writeAttributes(attributes)
        return framedPacket(writer.data)
    }

    private func framedPacket(_ body: Data) -> Data {
        let saved = outbound
        outbound = Data()
        send(body)
        let packet = outbound
        outbound = saved
        return packet
    }

    private func process(packet: (type: UInt8, payload: Data)) {
        if packet.type == SFTPPacketType.initialize.rawValue {
            guard answersInit else {
                return
            }
            var writer = SFTPWriter()
            writer.writeByte(SFTPPacketType.version.rawValue)
            writer.writeUInt32(3)
            for (name, value) in extensions.sorted(by: { $0.key < $1.key }) {
                writer.writeString(name)
                writer.writeString(value)
            }
            send(writer.data)
            return
        }
        var reader = SFTPReader(packet.payload)
        guard let id = try? reader.readUInt32() else {
            return
        }
        let body = Data(packet.payload.dropFirst(4))
        var first = SFTPReader(body)
        let firstPath = (try? first.readPath()).map { $0 }
        let request = Request(type: packet.type, id: id, body: body, firstPath: firstPath)
        requestTypes.append(packet.type)
        requestLog.append(request)
        lastBodies[packet.type] = body
        if let intercept {
            switch intercept(request, self) {
            case .handle:
                break
            case .handleWithoutReply:
                let saved = outbound
                respond(to: request)
                outbound = saved
                return
            case .drop:
                return
            case .hold:
                held.append(request)
                peakHeld = max(peakHeld, held.count)
                return
            case .reply(let packets):
                for packet in packets {
                    outbound.append(packet)
                }
                return
            case .disconnect:
                closed = true
                return
            }
        }
        respond(to: request)
    }

    private func resolve(_ path: SFTPPath, followLast: Bool, depth: Int = 0) -> SFTPPath {
        guard depth < 16, path.bytes.count > 1 else {
            return path
        }
        let parent = resolve(path.parent, followLast: true, depth: depth)
        let joined = parent.appending(path.lastComponent)
        guard followLast, case .symlink(let target)? = nodes[joined]?.kind else {
            return joined
        }
        let next = target.bytes.first == 0x2F ? target : parent.appending(target)
        return resolve(next, followLast: true, depth: depth + 1)
    }

    private func attributes(of entry: Entry) -> SFTPAttributes {
        SFTPAttributes(
            size: entry.size, permissions: entry.permissions, accessedAt: entry.mtime,
            modifiedAt: entry.mtime
        )
    }

    private func children(of directory: SFTPPath) -> [ListedEntry] {
        if let override = listingOverrides[directory] {
            return override
        }
        let prefix = directory.bytes == Data([0x2F]) ? Data([0x2F]) : directory.bytes + Data([0x2F])
        return nodes.compactMap { (path, entry) -> ListedEntry? in
            guard path.bytes.count > prefix.count, path.bytes.starts(with: prefix) else {
                return nil
            }
            let rest = path.bytes.dropFirst(prefix.count)
            guard !rest.contains(0x2F) else {
                return nil
            }
            return ListedEntry(name: SFTPPath(bytes: Data(rest)), attributes: attributes(of: entry))
        }.sorted { $0.name.bytes.lexicographicallyPrecedes($1.name.bytes) }
    }

    private func handleBytes(_ handle: UInt32) -> Data {
        Data([UInt8(handle >> 24 & 0xff), UInt8(handle >> 16 & 0xff), UInt8(handle >> 8 & 0xff), UInt8(handle & 0xff)])
    }

    private func readHandle(_ reader: inout SFTPReader) -> UInt32? {
        guard let bytes = try? reader.readStringBytes(), bytes.count == 4 else {
            return nil
        }
        let base = bytes.startIndex
        return UInt32(bytes[base]) << 24 | UInt32(bytes[base + 1]) << 16
            | UInt32(bytes[base + 2]) << 8 | UInt32(bytes[base + 3])
    }

    private func respond(to request: Request) {
        let id = request.id
        var reader = SFTPReader(request.body)
        switch request.type {
        case SFTPPacketType.open.rawValue:
            guard let path = try? reader.readPath(), let flagBits = try? reader.readUInt32() else {
                return status(id, .badMessage)
            }
            let flags = SFTPOpenFlags(rawValue: flagBits)
            let attrs = try? reader.readAttributes()
            let target = resolve(path, followLast: true)
            if let existing = nodes[target] {
                if flags.contains(.create), flags.contains(.exclusive) {
                    return status(id, .failure, "exists")
                }
                if case .directory = existing.kind, flags.contains(.write) {
                    return status(id, .failure, "is a directory")
                }
                if flags.contains(.write), existing.mode & 0o200 == 0 {
                    return status(id, .permissionDenied)
                }
                if flags.contains(.truncate) {
                    nodes[target]?.kind = .file(Data())
                }
            } else {
                guard flags.contains(.create) else {
                    return status(id, .noSuchFile, "No such file")
                }
                guard nodes[target.parent]?.kind != nil else {
                    return status(id, .noSuchFile, "No such directory")
                }
                let mode = (attrs?.permissions ?? 0o644) & 0o7777 & ~creationMask
                nodes[target] = Entry(kind: .file(Data()), mode: mode)
            }
            opens += 1
            let handle = nextHandle
            nextHandle += 1
            handles[handle] = OpenHandle(path: target, isDirectory: false)
            sendHandle(id, handle)
        case SFTPPacketType.opendir.rawValue:
            guard let path = try? reader.readPath() else {
                return status(id, .badMessage)
            }
            let target = resolve(path, followLast: true)
            guard case .directory? = nodes[target]?.kind else {
                return status(id, nodes[target] == nil ? .noSuchFile : .failure, "not a directory")
            }
            opendirs += 1
            let handle = nextHandle
            nextHandle += 1
            handles[handle] = OpenHandle(path: target, isDirectory: true)
            sendHandle(id, handle)
        case SFTPPacketType.close.rawValue:
            guard let handle = readHandle(&reader), handles[handle] != nil else {
                return status(id, .failure, "bad handle")
            }
            handles[handle] = nil
            closes += 1
            status(id, .ok)
        case SFTPPacketType.read.rawValue:
            guard let handle = readHandle(&reader), let offset = try? reader.readUInt64(),
                let length = try? reader.readUInt32(), let open = handles[handle]
            else {
                return status(id, .badMessage)
            }
            reads += 1
            guard let entry = nodes[open.path] else {
                return status(id, .failure)
            }
            let size = entry.size
            if offset >= size {
                return status(id, .endOfFile, "EOF")
            }
            let count = Int(min(UInt64(min(Int(length), maxReadChunk, maxReadLength)), size - offset))
            var bytes: Data
            switch entry.kind {
            case .file(let data):
                bytes = Data(data[Int(offset)..<Int(offset) + count])
            case .generated:
                bytes = Data((0..<count).map { MemoryServer.pattern(offset + UInt64($0)) })
            default:
                return status(id, .failure)
            }
            var writer = SFTPWriter()
            writer.writeByte(SFTPPacketType.data.rawValue)
            writer.writeUInt32(id)
            writer.writeBytes(bytes)
            send(writer.data)
        case SFTPPacketType.write.rawValue:
            guard let handle = readHandle(&reader), let offset = try? reader.readUInt64(),
                let bytes = try? reader.readStringBytes(), let open = handles[handle]
            else {
                return status(id, .badMessage)
            }
            writeRequests.append((open.path, offset, bytes.count))
            guard case .file(var data)? = nodes[open.path]?.kind else {
                return status(id, .failure)
            }
            let end = Int(offset) + bytes.count
            if data.count < end {
                data.append(Data(count: end - data.count))
            }
            data.replaceSubrange(Int(offset)..<end, with: bytes)
            nodes[open.path]?.kind = .file(data)
            status(id, .ok)
        case SFTPPacketType.stat.rawValue, SFTPPacketType.lstat.rawValue:
            guard let path = try? reader.readPath() else {
                return status(id, .badMessage)
            }
            let target = resolve(path, followLast: request.type == SFTPPacketType.stat.rawValue)
            guard let entry = nodes[target] else {
                return status(id, .noSuchFile, "No such file")
            }
            sendAttributes(id, attributes(of: entry))
        case SFTPPacketType.fstat.rawValue:
            guard let handle = readHandle(&reader), let open = handles[handle], let entry = nodes[open.path] else {
                return status(id, .failure)
            }
            sendAttributes(id, attributes(of: entry))
        case SFTPPacketType.setstat.rawValue, SFTPPacketType.fsetstat.rawValue:
            var path: SFTPPath?
            if request.type == SFTPPacketType.setstat.rawValue {
                path = try? reader.readPath()
            } else if let handle = readHandle(&reader) {
                path = handles[handle]?.path
            }
            guard let path, let attrs = try? reader.readAttributes(), nodes[resolve(path, followLast: true)] != nil else {
                return status(id, .noSuchFile)
            }
            let target = resolve(path, followLast: true)
            if let mode = attrs.permissions {
                nodes[target]?.mode = mode & 0o7777
            }
            if let mtime = attrs.modifiedAt {
                nodes[target]?.mtime = mtime
            }
            status(id, .ok)
        case SFTPPacketType.readdir.rawValue:
            guard let handle = readHandle(&reader), var open = handles[handle], open.isDirectory else {
                return status(id, .failure)
            }
            readdirs += 1
            let all = children(of: open.path)
            if open.listed >= all.count {
                return status(id, .endOfFile, "EOF")
            }
            let slice = all[open.listed..<min(all.count, open.listed + readdirBatch)]
            open.listed += slice.count
            handles[handle] = open
            var writer = SFTPWriter()
            writer.writeByte(SFTPPacketType.name.rawValue)
            writer.writeUInt32(id)
            writer.writeUInt32(UInt32(slice.count))
            for item in slice {
                writer.writePath(item.name)
                writer.writeString("longname")
                writer.writeAttributes(item.attributes)
            }
            send(writer.data)
        case SFTPPacketType.mkdir.rawValue:
            guard let given = try? reader.readPath() else {
                return status(id, .badMessage)
            }
            let path = resolve(given, followLast: false)
            if nodes[path] != nil {
                return status(id, .failure, "exists")
            }
            guard case .directory? = nodes[path.parent]?.kind else {
                return status(id, .noSuchFile)
            }
            nodes[path] = Entry(kind: .directory, mode: 0o755)
            status(id, .ok)
        case SFTPPacketType.rmdir.rawValue, SFTPPacketType.remove.rawValue:
            guard let path = try? reader.readPath(), nodes[path] != nil else {
                return status(id, .noSuchFile)
            }
            let isDirectory: Bool
            if case .directory? = nodes[path]?.kind {
                isDirectory = true
            } else {
                isDirectory = false
            }
            if isDirectory != (request.type == SFTPPacketType.rmdir.rawValue) {
                return status(id, .failure, "wrong type")
            }
            if isDirectory, !children(of: path).isEmpty {
                return status(id, .failure, "not empty")
            }
            nodes[path] = nil
            status(id, .ok)
        case SFTPPacketType.rename.rawValue:
            guard let from = try? reader.readPath(), let to = try? reader.readPath() else {
                return status(id, .badMessage)
            }
            rename(id, from, to, replace: false)
        case SFTPPacketType.readlink.rawValue:
            guard let path = try? reader.readPath(), case .symlink(let target)? = nodes[path]?.kind else {
                return status(id, .noSuchFile)
            }
            sendName(id, target)
        case SFTPPacketType.symlink.rawValue:
            guard let target = try? reader.readPath(), let path = try? reader.readPath() else {
                return status(id, .badMessage)
            }
            if nodes[path] != nil {
                return status(id, .failure, "exists")
            }
            nodes[path] = Entry(kind: .symlink(target), mode: 0o777)
            status(id, .ok)
        case SFTPPacketType.realpath.rawValue:
            guard let path = try? reader.readPath() else {
                return status(id, .badMessage)
            }
            sendName(id, resolve(path, followLast: true))
        case SFTPPacketType.extended.rawValue:
            guard let name = try? reader.readString() else {
                return status(id, .badMessage)
            }
            switch name {
            case "posix-rename@openssh.com":
                guard let from = try? reader.readPath(), let to = try? reader.readPath() else {
                    return status(id, .badMessage)
                }
                rename(id, from, to, replace: true)
            case "fsync@openssh.com":
                status(id, .ok)
            case "limits@openssh.com":
                var writer = SFTPWriter()
                writer.writeByte(SFTPPacketType.extendedReply.rawValue)
                writer.writeUInt32(id)
                for value in limitValues {
                    writer.writeUInt64(value)
                }
                send(writer.data)
            case "expand-path@openssh.com":
                guard let path = try? reader.readPath() else {
                    return status(id, .badMessage)
                }
                if path.bytes.first == 0x7E {
                    sendName(id, SFTPPath(bytes: Data("/home/user".utf8) + path.bytes.dropFirst()))
                } else {
                    sendName(id, path)
                }
            case "hardlink@openssh.com":
                guard let existing = try? reader.readPath(), let path = try? reader.readPath() else {
                    return status(id, .badMessage)
                }
                guard let entry = nodes[existing] else {
                    return status(id, .noSuchFile)
                }
                guard nodes[path] == nil else {
                    return status(id, .failure, "exists")
                }
                nodes[path] = entry
                status(id, .ok)
            case "copy-data":
                guard let source = readHandle(&reader), let offset = try? reader.readUInt64(),
                    let length = try? reader.readUInt64(), let destination = readHandle(&reader),
                    let destinationOffset = try? reader.readUInt64(),
                    let from = handles[source], let to = handles[destination],
                    case .file(let sourceData)? = nodes[from.path]?.kind,
                    case .file(var targetData)? = nodes[to.path]?.kind
                else {
                    return status(id, .failure)
                }
                let start = min(Int(offset), sourceData.count)
                let end = length == 0 ? sourceData.count : min(start + Int(length), sourceData.count)
                let piece = sourceData[sourceData.startIndex + start..<sourceData.startIndex + end]
                let target = Int(destinationOffset)
                if targetData.count < target + piece.count {
                    targetData.append(Data(count: target + piece.count - targetData.count))
                }
                targetData.replaceSubrange(target..<target + piece.count, with: piece)
                nodes[to.path]?.kind = .file(targetData)
                status(id, .ok)
            case "statvfs@openssh.com":
                var writer = SFTPWriter()
                writer.writeByte(SFTPPacketType.extendedReply.rawValue)
                writer.writeUInt32(id)
                for value: UInt64 in [4096, 4096, 1000, 900, 800, 700, 600, 500, 42, 0, 255] {
                    writer.writeUInt64(value)
                }
                send(writer.data)
            default:
                status(id, .operationUnsupported)
            }
        default:
            status(id, .operationUnsupported)
        }
    }

    private func rename(_ id: UInt32, _ givenFrom: SFTPPath, _ givenTo: SFTPPath, replace: Bool) {
        let from = resolve(givenFrom, followLast: false)
        let to = resolve(givenTo, followLast: false)
        guard nodes[from] != nil else {
            return status(id, .noSuchFile)
        }
        if nodes[to] != nil, !replace {
            return status(id, .failure, "exists")
        }
        let prefix = from.bytes + Data([0x2F])
        let moving = nodes.filter { $0.key == from || $0.key.bytes.starts(with: prefix) }
        for (path, entry) in moving {
            nodes[path] = nil
            nodes[SFTPPath(bytes: to.bytes + path.bytes.dropFirst(from.bytes.count))] = entry
        }
        for (id, open) in handles where open.path == from || open.path.bytes.starts(with: prefix) {
            handles[id]?.path = SFTPPath(bytes: to.bytes + open.path.bytes.dropFirst(from.bytes.count))
        }
        status(id, .ok)
    }

    private func sendHandle(_ id: UInt32, _ handle: UInt32) {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.handle.rawValue)
        writer.writeUInt32(id)
        writer.writeBytes(handleBytes(handle))
        send(writer.data)
    }

    private func sendAttributes(_ id: UInt32, _ attrs: SFTPAttributes) {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.attrs.rawValue)
        writer.writeUInt32(id)
        writer.writeAttributes(attrs)
        send(writer.data)
    }

    private func sendName(_ id: UInt32, _ name: SFTPPath) {
        var writer = SFTPWriter()
        writer.writeByte(SFTPPacketType.name.rawValue)
        writer.writeUInt32(id)
        writer.writeUInt32(1)
        writer.writePath(name)
        writer.writeString("")
        writer.writeAttributes(SFTPAttributes())
        send(writer.data)
    }
}

func withMemoryClient(
    _ server: MemoryServer = MemoryServer(),
    configuration: SFTPClientConfiguration = SFTPClientConfiguration(),
    perform body: (SFTPClient, MemoryServer) async throws -> Void
) async throws {
    let client = SFTPClient(channel: server, configuration: configuration)
    try await client.start()
    do {
        try await body(client, server)
    } catch {
        await client.close()
        throw error
    }
    await client.close()
}
