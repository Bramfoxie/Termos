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

struct AIFileVersion: Hashable {
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ info: Darwin.stat) {
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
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
    public var parentIdentity: AIFileIdentity?
    var version: AIFileVersion?

    public init(
        path: String, identity: AIFileIdentity? = nil, byteCount: Int64? = nil,
        parentIdentity: AIFileIdentity? = nil
    ) {
        self.path = path
        self.identity = identity
        self.byteCount = byteCount
        self.parentIdentity = parentIdentity
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path.utf8.elementsEqual(rhs.path.utf8) && lhs.identity == rhs.identity
            && lhs.byteCount == rhs.byteCount && lhs.parentIdentity == rhs.parentIdentity
            && lhs.version == rhs.version
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Data(path.utf8))
        hasher.combine(identity)
        hasher.combine(byteCount)
        hasher.combine(parentIdentity)
        hasher.combine(version)
    }

    /// For a download destination: an existing file will be replaced.
    public var replacesExisting: Bool { identity != nil }
}

enum AILocalFileError: Error, Sendable, Equatable {
    case unavailable
    case changed
    case cancelled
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

final class AIRequestLifetime: Sendable {
    @TaskLocal static var current: AIRequestLifetime?

    private enum State { case pending, committed, abandoned }
    private let state = Mutex(State.pending)

    func abandon() -> Bool {
        state.withLock {
            guard $0 == .pending else { return false }
            $0 = .abandoned
            return true
        }
    }

    func commit(_ operation: () throws(AILocalFileError) -> Void) throws(AILocalFileError) {
        do {
            try state.withLock {
                guard $0 == .pending else { throw AILocalFileError.cancelled }
                try operation()
                $0 = .committed
            }
        } catch {
            throw (error as? AILocalFileError) ?? .io
        }
    }
}

final class AIPublicationGate: Sendable {
    struct Scope: Sendable {
        let hostID: UUID
        let sessionID: UUID
    }

    private struct State {
        var floor: UInt64 = 0
        var closed = false
        var hosts: [UUID: UInt64] = [:]
        var sessions: [UUID: UInt64] = [:]
        var active: [UUID: Scope?] = [:]

        func allows(_ generation: UInt64, scope: Scope?) -> Bool {
            guard !closed, generation >= floor else { return false }
            if let scope {
                return generation >= (hosts[scope.hostID] ?? floor) && generation >= (sessions[scope.sessionID] ?? floor)
            }
            return true
        }
    }

    private let state = Mutex(State())

    func invalidate(generation: UInt64, hostID: UUID? = nil, sessionID: UUID? = nil, closed: Bool = false) {
        state.withLock {
            $0.closed = closed
            if let hostID {
                $0.hosts[hostID] = generation
                $0.active = $0.active.filter { $0.value?.hostID != hostID }
            } else if let sessionID {
                $0.sessions[sessionID] = generation
                $0.active = $0.active.filter { $0.value?.sessionID != sessionID }
            } else {
                $0.floor = generation
                $0.active.removeAll()
            }
            if closed || $0.hosts.count + $0.sessions.count >= 1024 {
                $0.floor = generation
                $0.hosts.removeAll()
                $0.sessions.removeAll()
            }
        }
    }

    func allows(generation: UInt64, scope: Scope) -> Bool {
        state.withLock { $0.allows(generation, scope: scope) }
    }

    func register(generation: UInt64, scope: Scope?) -> UUID? {
        state.withLock {
            guard $0.allows(generation, scope: scope) else { return nil }
            let id = UUID()
            $0.active.updateValue(scope, forKey: id)
            return id
        }
    }

    func cancel(_ id: UUID) {
        state.withLock { _ = $0.active.removeValue(forKey: id) }
    }

    func publish(_ id: UUID, _ rename: () throws(AILocalFileError) -> Void) throws(AILocalFileError) {
        do {
            try state.withLock {
                guard $0.active.removeValue(forKey: id) != nil else { throw AILocalFileError.cancelled }
                try rename()
            }
        } catch {
            throw (error as? AILocalFileError) ?? .io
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
        var file = AILocalFile(path: resolved, identity: identity(info), byteCount: size)
        file.version = AIFileVersion(info)
        return file
    }

    /// Like `resolveSource` for a path that may not exist yet: the parent directory is resolved
    /// and the last component is kept.
    static func resolveDestination(_ path: String) -> AILocalFile {
        if let resolved = realPath(path), let info = metadata(of: resolved) {
            return destinationFile(path: resolved, target: identity(info))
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
        return destinationFile(path: joined, target: nil)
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
        guard Self.identity(info) == identity, Int64(info.st_size) == size, AIFileVersion(info) == approved.version else {
            close(descriptor)
            throw .changed
        }
        return AIFileReader(descriptor: descriptor, approved: approved)
    }

    private static func destinationFile(path: String, target: AIFileIdentity?) -> AILocalFile {
        guard let parts = split(path), let parent = metadata(of: parts.directory),
              (parent.st_mode & S_IFMT) == S_IFDIR else { return AILocalFile(path: path) }
        return AILocalFile(path: path, identity: target, parentIdentity: identity(parent))
    }

    private static func split(_ path: String) -> (directory: String, name: String)? {
        guard let slash = path.lastIndex(of: "/") else { return nil }
        let name = String(path[path.index(after: slash)...])
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return (slash == path.startIndex ? "/" : String(path[..<slash]), name)
    }

    static func identify(_ descriptor: Int32) -> AIFileIdentity? {
        var info = Darwin.stat()
        return fstat(descriptor, &info) == 0 ? identity(info) : nil
    }

    static func openDestination(_ approved: AILocalFile) throws(AILocalFileError) -> AIFileWriter {
        guard let parts = split(approved.path), let expected = approved.parentIdentity else { throw .unavailable }
        let parent = open(parts.directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw .unavailable }
        guard identify(parent) == expected else {
            close(parent)
            throw .changed
        }
        let temp = ".termos-ai-\(UUID().uuidString).part"
        guard mkdirat(parent, temp, 0o700) == 0 else {
            close(parent)
            throw .unavailable
        }
        let stage = openat(parent, temp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = Darwin.stat()
        guard stage >= 0, fstat(stage, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            if stage >= 0 { close(stage) }
            close(parent)
            throw .changed
        }
        let descriptor = openat(stage, AIFileWriter.payload, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            AIFileWriter.removeStage(parent: parent, stage: stage, temporary: temp)
            close(stage)
            close(parent)
            throw .unavailable
        }
        return AIFileWriter(
            descriptor: descriptor, parent: parent, stage: stage, directory: parts.directory,
            name: parts.name, temporary: temp, approved: approved)
    }
}

/// Reads an approved local file in bounded chunks off the caller's executor.
final class AIFileReader: AIByteSource, Sendable {
    private let descriptor: Mutex<Int32?>

    private let approved: AILocalFile

    init(descriptor: Int32, approved: AILocalFile) {
        self.descriptor = Mutex(descriptor)
        self.approved = approved
    }

    private func matchesApproval(_ descriptor: Int32) -> Bool {
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0, let named = AILocalPaths.metadata(of: approved.path),
              AILocalPaths.identity(named) == approved.identity else { return false }
        return Int64(info.st_size) == approved.byteCount && AIFileVersion(info) == approved.version
    }

    func validate() async throws {
        try await AIFileIO.run { [self] in
            try descriptor.withLock { fd in
                guard let fd, matchesApproval(fd) else { throw AILocalFileError.changed }
            }
        }
    }

    func read(maxLength: Int) async throws(AIServiceFailure) -> Data {
        let length = min(max(maxLength, 0), 1 << 20)
        guard length > 0 else { return Data() }
        do {
            return try await AIFileIO.run { [self] in
                try descriptor.withLock { fd -> Data in
                    guard let fd, matchesApproval(fd) else { throw AILocalFileError.changed }
                    var buffer = [UInt8](repeating: 0, count: length)
                    while true {
                        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, length) }
                        if count >= 0 {
                            guard matchesApproval(fd) else { throw AILocalFileError.changed }
                            return Data(buffer.prefix(count))
                        }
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
    static let payload = "file"
    private struct State {
        var descriptor: Int32?
        var written: Int64 = 0
        var finished = false
    }

    private let state: Mutex<State>
    private let parent: Int32
    private let stage: Int32
    private let directory: String
    private let name: String
    private let temporary: String
    private let approved: AILocalFile

    init(
        descriptor: Int32, parent: Int32, stage: Int32, directory: String,
        name: String, temporary: String, approved: AILocalFile
    ) {
        state = Mutex(State(descriptor: descriptor))
        self.parent = parent
        self.stage = stage
        self.directory = directory
        self.name = name
        self.temporary = temporary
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
                            guard count > 0 else { throw AILocalFileError.io }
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

    func commit(
        gate: AIPublicationGate = AIPublicationGate(), generation: UInt64 = 0,
        scope: AIPublicationGate.Scope? = nil
    ) async throws(AILocalFileError) {
        guard let id = gate.register(generation: generation, scope: scope) else {
            await discard()
            throw .cancelled
        }
        defer { gate.cancel(id) }
        let lifetime = AIRequestLifetime.current
        do {
            try await withTaskCancellationHandler {
                try await AIFileIO.run { [self] in
                    try state.withLock { state in
                        guard let descriptor = state.descriptor else { throw AILocalFileError.io }
                        guard fsync(descriptor) == 0 else { throw AILocalFileError.io }
                        try gate.publish(id) { () throws(AILocalFileError) in
                            if let lifetime {
                                try lifetime.commit { () throws(AILocalFileError) in try publish(descriptor) }
                            } else {
                                try publish(descriptor)
                            }
                        }
                        state.descriptor = nil
                        state.finished = true
                        Darwin.close(descriptor)
                        Self.removeStage(parent: parent, stage: stage, temporary: temporary)
                    }
                }
            } onCancel: {
                gate.cancel(id)
            }
        } catch {
            await discard()
            throw (error as? AILocalFileError) ?? .io
        }
    }

    private func publish(_ descriptor: Int32) throws(AILocalFileError) {
        guard let namedParent = AILocalPaths.metadata(of: directory),
              AILocalPaths.identity(namedParent) == approved.parentIdentity else { throw .changed }
        guard isStagedFile(descriptor) else { throw .changed }
        guard let expected = approved.identity else {
            guard renameatx_np(stage, Self.payload, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? .changed : .io
            }
            return
        }
        var existing = Darwin.stat()
        guard fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0,
              (existing.st_mode & S_IFMT) == S_IFREG,
              AILocalPaths.identity(existing) == expected else { throw .changed }
        _ = fchmod(descriptor, existing.st_mode & 0o777)
        // Darwin does not provide a rename conditional on an existing inode.
        guard renameat(stage, Self.payload, parent, name) == 0 else { throw .io }
    }

    private func isStagedFile(_ descriptor: Int32) -> Bool {
        var entry = Darwin.stat()
        return fstatat(stage, Self.payload, &entry, AT_SYMLINK_NOFOLLOW) == 0
            && AILocalPaths.identify(descriptor) == AILocalPaths.identity(entry)
    }

    static func removeStage(parent: Int32, stage: Int32, temporary: String) {
        var entry = Darwin.stat()
        guard fstatat(parent, temporary, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              AILocalPaths.identify(stage) == AILocalPaths.identity(entry) else { return }
        unlinkat(parent, temporary, AT_REMOVEDIR)
    }

    func discard() async {
        _ = try? await AIFileIO.run { [self] in abort() }
    }

    func abort() {
        let pending: Int32?? = state.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.descriptor = nil }
            return .some(state.descriptor)
        }
        guard let pending else { return }
        if let descriptor = pending {
            if isStagedFile(descriptor) { unlinkat(stage, Self.payload, 0) }
            Darwin.close(descriptor)
        }
        Self.removeStage(parent: parent, stage: stage, temporary: temporary)
    }

    deinit {
        abort()
        Darwin.close(stage)
        Darwin.close(parent)
    }
}

/// In-memory source for inline uploads.
final class AIMemorySource: AIByteSource, Sendable {
    private let bytes: Data
    private let offset = Mutex(0)

    init(_ bytes: Data) { self.bytes = Data(bytes) }

    func read(maxLength: Int) async throws(AIServiceFailure) -> Data {
        offset.withLock { offset in
            let end = offset + min(bytes.count - offset, max(maxLength, 0))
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
