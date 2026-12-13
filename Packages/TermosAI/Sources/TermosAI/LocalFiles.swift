import Darwin
import Foundation
import Synchronization

public struct AIFileIdentity: Sendable, Hashable {
    public var device: UInt64
    public var inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// A local path as the user approves it: fully resolved, with the identity of the file that
/// exists there at approval time.
public struct AILocalFile: Sendable, Hashable {
    public var path: String
    /// Nil when nothing exists at the path.
    public var identity: AIFileIdentity?
    /// Size of an upload source at approval time. Nil for destinations.
    public var byteCount: Int64?

    public init(path: String, identity: AIFileIdentity? = nil, byteCount: Int64? = nil) {
        self.path = path
        self.identity = identity
        self.byteCount = byteCount
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.identity == rhs.identity && lhs.byteCount == rhs.byteCount
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Data(path.utf8))
        hasher.combine(identity)
        hasher.combine(byteCount)
    }

    /// For a download destination: an existing file will be replaced.
    public var replacesExisting: Bool { identity != nil }
}

enum AILocalFileError: Error, Sendable, Equatable {
    case unavailable
    case changed
    case io
}

enum AIFileIO {
    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

enum AILocalPaths {
    /// Resolves symlinks and relative parts and records the identity of an existing file. Reads
    /// metadata only; the file is never opened.
    static func resolveSource(_ path: String) -> AILocalFile {
        guard let resolved = realPath(path) else { return AILocalFile(path: lexical(path)) }
        guard let info = metadata(of: resolved) else { return AILocalFile(path: resolved) }
        let size = (info.st_mode & S_IFMT) == S_IFREG ? Int64(info.st_size) : nil
        return AILocalFile(path: resolved, identity: identity(info), byteCount: size)
    }

    /// Like `resolveSource` for a path that may not exist yet: the parent directory is resolved
    /// and the last component is kept.
    static func resolveDestination(_ path: String) -> AILocalFile {
        if let resolved = realPath(path), let info = metadata(of: resolved) {
            return AILocalFile(path: resolved, identity: identity(info))
        }
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return AILocalFile(path: lexical(path)) }
        let name = String(trimmed[trimmed.index(after: slash)...])
        let parent = slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
        guard !name.isEmpty, name != ".", name != "..", let resolvedParent = realPath(parent) else {
            return AILocalFile(path: lexical(path))
        }
        let joined = resolvedParent == "/" ? "/" + name : resolvedParent + "/" + name
        return AILocalFile(path: joined)
    }

    static func realPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard realpath(path, &buffer) != nil else { return nil }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func lexical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardized.path
    }

    static func metadata(of path: String) -> Darwin.stat? {
        var info = Darwin.stat()
        return stat(path, &info) == 0 ? info : nil
    }

    static func identity(_ info: Darwin.stat) -> AIFileIdentity {
        AIFileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
    }

    static func openSource(_ approved: AILocalFile) throws(AILocalFileError) -> AIFileReader {
        guard let identity = approved.identity, let size = approved.byteCount else { throw .unavailable }
        let descriptor = open(approved.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw .unavailable }
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw .unavailable
        }
        guard Self.identity(info) == identity, Int64(info.st_size) == size else {
            close(descriptor)
            throw .changed
        }
        return AIFileReader(descriptor: descriptor)
    }

    static func openDestination(_ approved: AILocalFile) throws(AILocalFileError) -> AIFileWriter {
        guard let slash = approved.path.lastIndex(of: "/") else { throw .unavailable }
        let directory = slash == approved.path.startIndex ? "/" : String(approved.path[..<slash])
        let temporary = (directory == "/" ? "" : directory) + "/.termos-ai-\(UUID().uuidString).part"
        let descriptor = open(
            temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .unavailable }
        return AIFileWriter(descriptor: descriptor, temporaryPath: temporary, approved: approved)
    }
}

/// Reads an approved local file in bounded chunks off the caller's executor.
final class AIFileReader: AIByteSource, Sendable {
    private let descriptor: Mutex<Int32?>

    init(descriptor: Int32) { self.descriptor = Mutex(descriptor) }

    func read(maxLength: Int) async throws(AIServiceFailure) -> Data {
        let length = min(max(maxLength, 1), 1 << 20)
        do {
            return try await AIFileIO.run { [self] in
                try descriptor.withLock { fd -> Data in
                    guard let fd else { throw AILocalFileError.io }
                    var buffer = [UInt8](repeating: 0, count: length)
                    while true {
                        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, length) }
                        if count >= 0 { return Data(buffer.prefix(count)) }
                        if errno != EINTR { throw AILocalFileError.io }
                    }
                }
            }
        } catch {
            throw .localIO
        }
    }

    func close() {
        descriptor.withLock { fd in
            if let value = fd { Darwin.close(value) }
            fd = nil
        }
    }

    deinit { close() }
}

/// Writes a download to a temporary file beside the destination and moves it into place only
/// when the destination is still what the user approved.
final class AIFileWriter: AIByteSink, Sendable {
    private struct State {
        var descriptor: Int32?
        var written: Int64 = 0
        var finished = false
    }

    private let state: Mutex<State>
    private let temporaryPath: String
    private let approved: AILocalFile

    init(descriptor: Int32, temporaryPath: String, approved: AILocalFile) {
        state = Mutex(State(descriptor: descriptor))
        self.temporaryPath = temporaryPath
        self.approved = approved
    }

    var maximumByteCount: Int64? { nil }

    var bytesWritten: Int64 { state.withLock { $0.written } }

    func write(_ chunk: Data) async throws(AIServiceFailure) {
        do {
            try await AIFileIO.run { [self] in
                try state.withLock { state in
                    guard let fd = state.descriptor else { throw AILocalFileError.io }
                    try chunk.withUnsafeBytes { raw in
                        var offset = 0
                        while offset < raw.count {
                            let count = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                            if count < 0 {
                                if errno == EINTR { continue }
                                throw AILocalFileError.io
                            }
                            offset += count
                        }
                    }
                    state.written += Int64(chunk.count)
                }
            }
        } catch {
            throw .localIO
        }
    }

    /// Moves the temporary file to the approved path. Fails when the destination changed.
    func commit() async throws(AILocalFileError) {
        let temporary = temporaryPath
        let approved = approved
        let descriptor: Int32? = state.withLock { state in
            defer { state.descriptor = nil }
            return state.descriptor
        }
        guard let descriptor else { throw .io }
        do {
            try await AIFileIO.run {
                defer { Darwin.close(descriptor) }
                guard fsync(descriptor) == 0 else { throw AILocalFileError.io }
                guard let identity = approved.identity else {
                    guard renamex_np(temporary, approved.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw errno == EEXIST ? AILocalFileError.changed : AILocalFileError.io
                    }
                    return
                }
                var existing = Darwin.stat()
                guard lstat(approved.path, &existing) == 0, (existing.st_mode & S_IFMT) == S_IFREG,
                      AILocalPaths.identity(existing) == identity else {
                    throw AILocalFileError.changed
                }
                _ = fchmod(descriptor, existing.st_mode & 0o7777)
                guard rename(temporary, approved.path) == 0 else { throw AILocalFileError.io }
            }
        } catch {
            unlink(temporary)
            throw (error as? AILocalFileError) ?? .io
        }
        state.withLock { $0.finished = true }
    }

    func abort() {
        let pending: Int32?? = state.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.descriptor = nil }
            return .some(state.descriptor)
        }
        guard let pending else { return }
        if let descriptor = pending { Darwin.close(descriptor) }
        unlink(temporaryPath)
    }

    deinit { abort() }
}

/// In-memory source for inline uploads.
final class AIMemorySource: AIByteSource, Sendable {
    private let bytes: Data
    private let offset = Mutex(0)

    init(_ bytes: Data) { self.bytes = Data(bytes) }

    func read(maxLength: Int) async throws(AIServiceFailure) -> Data {
        offset.withLock { offset in
            let end = min(bytes.count, offset + max(maxLength, 1))
            defer { offset = end }
            return Data(bytes[offset..<end])
        }
    }
}

/// In-memory sink for inline downloads. It refuses bytes past its limit while they arrive.
final class AIMemorySink: AIByteSink, Sendable {
    private struct State {
        var data = Data()
        var overflowed = false
    }

    private let state = Mutex(State())
    let limit: Int64

    init(limit: Int) { self.limit = Int64(limit) }

    var maximumByteCount: Int64? { limit }

    func write(_ chunk: Data) async throws(AIServiceFailure) {
        let accepted = state.withLock { state in
            guard !state.overflowed, Int64(state.data.count) + Int64(chunk.count) <= limit else {
                state.overflowed = true
                return false
            }
            state.data.append(chunk)
            return true
        }
        if !accepted { throw .limitExceeded }
    }

    var overflowed: Bool { state.withLock { $0.overflowed } }
    var contents: Data { state.withLock { $0.data } }
}
