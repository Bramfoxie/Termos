import Foundation

/// Runs blocking local file system calls on a private queue.
struct LocalIO: Sendable {
    private let queue: DispatchQueue

    init() {
        self.queue = DispatchQueue(label: "com.termos.sftp.localio", qos: .utility)
    }

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func fileExists(at url: URL) async -> Bool {
        (try? await run { FileManager.default.fileExists(atPath: url.path) }) ?? false
    }

    func fileSize(at url: URL) async -> UInt64 {
        do {
            return try await run {
                let values = try? FileManager.default.attributesOfItem(atPath: url.path)
                return (values?[.size] as? NSNumber)?.uint64Value ?? 0
            }
        } catch {
            return 0
        }
    }
}

struct LocalMetadata: Sendable {
    var modificationDate: Date?
    var permissions: UInt32?
    var type: String

    static func read(atPath path: String) throws -> LocalMetadata {
        let values = try FileManager.default.attributesOfItem(atPath: path)
        return LocalMetadata(
            modificationDate: values[.modificationDate] as? Date,
            permissions: (values[.posixPermissions] as? NSNumber)?.uint32Value,
            type: (values[.type] as? FileAttributeType)?.rawValue
                ?? FileAttributeType.typeUnknown.rawValue
        )
    }
}

final class LocalFile: @unchecked Sendable {
    private let io: LocalIO
    private var fd: Int32 = -1

    init(io: LocalIO) {
        self.io = io
    }

    func openForReading(_ url: URL) async throws {
        try await io.run {
            self.closeIfOpen()
            self.fd = try rawOpen(path: url.path, flags: O_RDONLY)
        }
    }

    func createForWriting(_ url: URL) async throws {
        try await io.run {
            if FileManager.default.fileExists(atPath: url.path) {
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                if isDirectory.boolValue {
                    throw SFTPError.typeMismatch(path: url.path)
                }
                try FileManager.default.removeItem(at: url)
            }
            self.closeIfOpen()
            self.fd = try rawOpen(
                path: url.path, flags: O_RDWR | O_CREAT | O_TRUNC, mode: 0o666
            )
        }
    }

    func openForUpdating(_ url: URL) async throws {
        try await io.run {
            self.closeIfOpen()
            self.fd = try rawOpen(path: url.path, flags: O_RDWR | O_CREAT, mode: 0o666)
        }
    }

    func size() async throws -> UInt64 {
        try await io.run {
            let fd = try self.openDescriptor()
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
            }
            return UInt64(info.st_size)
        }
    }

    func read(offset: UInt64, length: Int) async throws -> Data {
        try await io.run {
            let fd = try self.openDescriptor()
            var out = Data()
            out.reserveCapacity(min(length, 256 * 1024))
            var remaining = length
            var position = offset
            while remaining > 0 {
                let chunk = min(remaining, 256 * 1024)
                var buffer = [UInt8](repeating: 0, count: chunk)
                let got = buffer.withUnsafeMutableBytes { pointer in
                    pread(fd, pointer.baseAddress!, chunk, off_t(position))
                }
                if got < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
                }
                if got == 0 {
                    break
                }
                out.append(contentsOf: buffer.prefix(got))
                remaining -= got
                position += UInt64(got)
            }
            return out
        }
    }

    func write(offset: UInt64, data: Data) async throws {
        try await io.run {
            let fd = try self.openDescriptor()
            try data.withUnsafeBytes { pointer in
                var written = 0
                var position = offset
                while written < data.count {
                    let result = pwrite(
                        fd, pointer.baseAddress!.advanced(by: written),
                        data.count - written, off_t(position)
                    )
                    if result < 0 {
                        if errno == EINTR {
                            continue
                        }
                        throw NSError(
                            domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil
                        )
                    }
                    written += result
                    position += UInt64(result)
                }
            }
        }
    }

    func synchronize() async throws {
        try await io.run {
            let fd = try self.openDescriptor()
            guard fsync(fd) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
            }
        }
    }

    func close() async {
        try? await io.run {
            self.closeIfOpen()
        }
    }

    private func openDescriptor() throws -> Int32 {
        guard fd >= 0 else {
            throw SFTPError.closed
        }
        return fd
    }

    private func closeIfOpen() {
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }
}

private func rawOpen(path: String, flags: Int32, mode: mode_t = 0) throws -> Int32 {
    let fd = path.withCString { pointer in
        Darwin.open(pointer, flags, mode)
    }
    guard fd >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
    }
    return fd
}

/// Options for download and upload. Resume compares sizes only; content is
/// not verified.
public struct SFTPTransferOptions: Sendable {
    /// Pipelined read or write requests in flight. At least 1.
    public var pipelineDepth: Int
    /// Size of each read or write request. At least 1.
    public var chunkSize: Int
    /// Continue from the existing partial file instead of starting over.
    /// Completion is verified by size, content is not verified.
    public var resume: Bool
    /// Download to a temporary file next to the target and rename on
    /// success. On failure or cancellation the temporary file is removed
    /// unless resume is set.
    public var atomic: Bool
    /// Copy modification time and permissions from source to target.
    public var preserveAttributes: Bool
    /// Follow symbolic links during recursive transfers instead of
    /// recreating them. Directory depth is capped at 64 either way.
    public var followSymlinks: Bool

    public init(
        pipelineDepth: Int = 16,
        chunkSize: Int = 32 * 1024,
        resume: Bool = false,
        atomic: Bool = true,
        preserveAttributes: Bool = false,
        followSymlinks: Bool = false
    ) {
        self.pipelineDepth = max(1, pipelineDepth)
        self.chunkSize = max(1, chunkSize)
        self.resume = resume
        self.atomic = atomic
        self.preserveAttributes = preserveAttributes
        self.followSymlinks = followSymlinks
    }
}

public struct SFTPTransferProgress: Sendable {
    /// Bytes transferred so far, including any resumed prefix.
    public var completedBytes: UInt64
    /// Total bytes when known. Nil while walking a directory tree.
    public var totalBytes: UInt64?

    public init(completedBytes: UInt64, totalBytes: UInt64?) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }
}

private struct ReadChunk: Sendable {
    var offset: UInt64
    var requested: Int
    var bytes: Data
}

extension SFTPClient {
    /// Progress stream with newest value buffering; the transfer finishes it.
    public static func makeProgressStream() -> (
        AsyncStream<SFTPTransferProgress>, AsyncStream<SFTPTransferProgress>.Continuation
    ) {
        AsyncStream<SFTPTransferProgress>.makeStream(
            of: SFTPTransferProgress.self, bufferingPolicy: .bufferingNewest(1)
        )
    }

    public func download(
        remotePath: String,
        to localURL: URL,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil
    ) async throws {
        defer { progress?.finish() }
        let io = LocalIO()
        let remoteAttributes = try? await stat(remotePath)
        let remoteSize = remoteAttributes?.size
        let partialURL =
            options.atomic ? localURL.appendingPathExtension("sftp-part") : localURL
        let candidateExists = await io.fileExists(at: partialURL)
        var startOffset: UInt64 = 0
        if options.resume, candidateExists {
            startOffset = await io.fileSize(at: partialURL)
            if let remoteSize, startOffset > remoteSize {
                startOffset = 0
            } else if let remoteSize, startOffset == remoteSize {
                if options.atomic {
                    try await io.run { try Self.replaceLocalItem(at: localURL, with: partialURL) }
                }
                progress?.yield(
                    SFTPTransferProgress(completedBytes: remoteSize, totalBytes: remoteSize)
                )
                return
            }
        }
        try await io.run {
            try FileManager.default.createDirectory(
                at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
        }
        let file = LocalFile(io: io)
        if startOffset > 0 {
            try await file.openForUpdating(partialURL)
        } else {
            try await file.createForWriting(partialURL)
        }
        var handle: SFTPHandle?
        do {
            let opened = try await open(remotePath, flags: [.read])
            handle = opened
            try await downloadBody(
                handle: opened, from: startOffset, total: remoteSize, file: file,
                options: options, progress: progress
            )
            try await file.synchronize()
            await file.close()
            try await close(opened)
            if let remoteSize {
                let written = await io.fileSize(at: partialURL)
                guard written == remoteSize else {
                    throw SFTPError.unexpectedEndOfFile
                }
            }
        } catch {
            await file.close()
            if let handle {
                await abandonHandleUnconditionally(handle)
            }
            if !options.resume {
                await removeLocalItem(at: partialURL, io: io)
            }
            throw error
        }
        do {
            if options.atomic {
                try await io.run { try Self.replaceLocalItem(at: localURL, with: partialURL) }
            }
        } catch {
            if !options.resume {
                await removeLocalItem(at: partialURL, io: io)
            }
            throw error
        }
        if options.preserveAttributes, let remoteAttributes {
            try await io.run {
                try Self.applyLocalAttributes(at: localURL, from: remoteAttributes)
            }
        }
        let completed = await io.fileSize(at: localURL)
        progress?.yield(SFTPTransferProgress(completedBytes: completed, totalBytes: remoteSize))
    }

    public func upload(
        localURL: URL,
        to remotePath: String,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil
    ) async throws {
        defer { progress?.finish() }
        let io = LocalIO()
        let metadata = try await io.run { try LocalMetadata.read(atPath: localURL.path) }
        guard metadata.type != FileAttributeType.typeDirectory.rawValue else {
            throw SFTPError.typeMismatch(path: localURL.path)
        }
        let file = LocalFile(io: io)
        try await file.openForReading(localURL)
        let localSize = try await file.size()
        let remoteSize = try? await stat(remotePath).size
        var startOffset: UInt64 = 0
        var flags: SFTPOpenFlags = [.write, .create, .truncate]
        if options.resume, let remoteSize {
            if remoteSize == localSize {
                await file.close()
                progress?.yield(
                    SFTPTransferProgress(completedBytes: localSize, totalBytes: localSize)
                )
                return
            } else if remoteSize < localSize {
                startOffset = remoteSize
                flags = [.write, .create]
            }
        }
        let localAttributes = metadata
        var handle: SFTPHandle?
        do {
            let opened = try await open(remotePath, flags: flags)
            handle = opened
            try await uploadBody(
                handle: opened, from: startOffset, total: localSize, file: file,
                options: options, progress: progress
            )
            await file.close()
            try await close(opened)
            let written = try await stat(remotePath).size
            guard written == localSize else {
                throw SFTPError.unexpectedEndOfFile
            }
        } catch {
            await file.close()
            if let handle {
                await abandonHandleUnconditionally(handle)
            }
            throw error
        }
        if options.preserveAttributes {
            try await setRemoteAttributes(at: remotePath, from: localAttributes)
        }
        progress?.yield(SFTPTransferProgress(completedBytes: localSize, totalBytes: localSize))
    }

    public func downloadDirectory(
        remotePath: String,
        to localURL: URL,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil
    ) async throws {
        defer { progress?.finish() }
        try await downloadDirectory(
            remotePath: remotePath, to: localURL, options: options, progress: progress, depth: 0
        )
    }

    public func uploadDirectory(
        localURL: URL,
        to remotePath: String,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil
    ) async throws {
        defer { progress?.finish() }
        try await uploadDirectory(
            localURL: localURL, to: remotePath, options: options, progress: progress, depth: 0
        )
    }

    private func downloadBody(
        handle: SFTPHandle,
        from startOffset: UInt64,
        total: UInt64?,
        file: LocalFile,
        options: SFTPTransferOptions,
        progress: AsyncStream<SFTPTransferProgress>.Continuation?
    ) async throws {
        let depth = options.pipelineDepth
        let chunkSize = options.chunkSize
        let limit = total ?? UInt64.max
        var nextOffset = startOffset
        var nextWrite = startOffset
        var staged: [UInt64: Data] = [:]
        var finished = false
        progress?.yield(SFTPTransferProgress(completedBytes: startOffset, totalBytes: total))
        try await withThrowingTaskGroup(of: ReadChunk.self) { group in
            var inFlight = 0
            while !finished || inFlight > 0 {
                while inFlight < depth, !finished, nextOffset < limit {
                    let remaining = limit - nextOffset
                    let length = remaining > UInt64(chunkSize) ? chunkSize : Int(remaining)
                    let offset = nextOffset
                    nextOffset += UInt64(length)
                    inFlight += 1
                    group.addTask {
                        let bytes = try await self.read(handle, offset: offset, length: length)
                        return ReadChunk(offset: offset, requested: length, bytes: bytes)
                    }
                }
                if inFlight == 0 {
                    break
                }
                guard let chunk = try await group.next() else {
                    break
                }
                inFlight -= 1
                guard chunk.bytes.count <= chunk.requested else {
                    throw SFTPError.badMessage
                }
                if chunk.bytes.isEmpty {
                    finished = true
                } else {
                    staged[chunk.offset] = chunk.bytes
                    if chunk.bytes.count < chunk.requested {
                        let missing = chunk.requested - chunk.bytes.count
                        let offset = chunk.offset + UInt64(chunk.bytes.count)
                        inFlight += 1
                        group.addTask {
                            let bytes = try await self.read(
                                handle, offset: offset, length: missing
                            )
                            return ReadChunk(offset: offset, requested: missing, bytes: bytes)
                        }
                    }
                }
                while let data = staged.removeValue(forKey: nextWrite) {
                    try await file.write(offset: nextWrite, data: data)
                    nextWrite += UInt64(data.count)
                    progress?.yield(
                        SFTPTransferProgress(completedBytes: nextWrite, totalBytes: total)
                    )
                }
            }
        }
    }

    private func uploadBody(
        handle: SFTPHandle,
        from startOffset: UInt64,
        total: UInt64,
        file: LocalFile,
        options: SFTPTransferOptions,
        progress: AsyncStream<SFTPTransferProgress>.Continuation?
    ) async throws {
        let depth = options.pipelineDepth
        let chunkSize = options.chunkSize
        var nextOffset = startOffset
        var completed = startOffset
        progress?.yield(SFTPTransferProgress(completedBytes: completed, totalBytes: total))
        try await withThrowingTaskGroup(of: UInt64.self) { group in
            var inFlight = 0
            while nextOffset < total || inFlight > 0 {
                while inFlight < depth, nextOffset < total {
                    let remaining = total - nextOffset
                    let length = remaining > UInt64(chunkSize) ? chunkSize : Int(remaining)
                    let offset = nextOffset
                    nextOffset += UInt64(length)
                    inFlight += 1
                    group.addTask {
                        let data = try await file.read(offset: offset, length: length)
                        try await self.write(handle, offset: offset, data: data)
                        return UInt64(data.count)
                    }
                }
                if inFlight == 0 {
                    break
                }
                guard let written = try await group.next() else {
                    break
                }
                inFlight -= 1
                completed += written
                progress?.yield(SFTPTransferProgress(completedBytes: completed, totalBytes: total))
            }
        }
    }

    private func downloadDirectory(
        remotePath: String,
        to localURL: URL,
        options: SFTPTransferOptions,
        progress: AsyncStream<SFTPTransferProgress>.Continuation?,
        depth: Int
    ) async throws {
        guard depth <= 64 else {
            throw SFTPError.directoryTooDeep(path: remotePath)
        }
        let io = LocalIO()
        let base = Self.normalizedRemoteDirectory(remotePath)
        if await io.fileExists(at: localURL) {
            let isDirectory = try await io.run {
                var flag: ObjCBool = false
                FileManager.default.fileExists(atPath: localURL.path, isDirectory: &flag)
                return flag.boolValue
            }
            guard isDirectory else {
                throw SFTPError.typeMismatch(path: localURL.path)
            }
        } else {
            try await io.run {
                try FileManager.default.createDirectory(
                    at: localURL, withIntermediateDirectories: true
                )
            }
        }
        let basePrefix = localURL.standardizedFileURL.path
        var iterator = directoryEntries(at: base).makeAsyncIterator()
        while let entry = try await iterator.next() {
            let name = try validatedEntryName(entry.filename, in: base)
            let remoteChild = base == "/" ? "/" + name : base + "/" + name
            let localChild = localURL.appendingPathComponent(name, isDirectory: false)
            let childPath = localChild.standardizedFileURL.path
            guard childPath == basePrefix || childPath.hasPrefix(basePrefix + "/") else {
                throw SFTPError.pathEscapesBase(path: remoteChild)
            }
            if entry.attributes.isSymbolicLink, !options.followSymlinks {
                let target = try await readlink(remoteChild).string
                try await io.run {
                    if FileManager.default.fileExists(atPath: localChild.path) {
                        try FileManager.default.removeItem(at: localChild)
                    }
                    try FileManager.default.createSymbolicLink(
                        atPath: localChild.path, withDestinationPath: target
                    )
                }
                continue
            }
            let attributes: SFTPAttributes
            if entry.attributes.fileType != nil {
                attributes = entry.attributes
            } else if options.followSymlinks {
                attributes = try await stat(remoteChild)
            } else {
                attributes = try await lstat(remoteChild)
            }
            if attributes.isSymbolicLink {
                let resolved = try await stat(remoteChild)
                if resolved.isDirectory {
                    try await downloadDirectory(
                        remotePath: remoteChild, to: localChild, options: options,
                        progress: progress, depth: depth + 1
                    )
                } else {
                    try await download(
                        remotePath: remoteChild, to: localChild, options: options,
                        progress: progress
                    )
                }
            } else if attributes.isDirectory {
                try await downloadDirectory(
                    remotePath: remoteChild, to: localChild, options: options,
                    progress: progress, depth: depth + 1
                )
            } else if attributes.isRegularFile || attributes.fileType == nil {
                try await download(
                    remotePath: remoteChild, to: localChild, options: options,
                    progress: progress
                )
            } else {
                throw SFTPError.typeMismatch(path: remoteChild)
            }
        }
        if options.preserveAttributes {
            let attributes = try await stat(base)
            try await io.run {
                try Self.applyLocalAttributes(at: localURL, from: attributes)
            }
        }
    }

    private func uploadDirectory(
        localURL: URL,
        to remotePath: String,
        options: SFTPTransferOptions,
        progress: AsyncStream<SFTPTransferProgress>.Continuation?,
        depth: Int
    ) async throws {
        guard depth <= 64 else {
            throw SFTPError.directoryTooDeep(path: remotePath)
        }
        let io = LocalIO()
        let base = Self.normalizedRemoteDirectory(remotePath)
        do {
            try await makeDirectory(base)
        } catch SFTPError.serverStatus(let code, _) where code == .failure {
            let attributes = try await stat(base)
            guard attributes.isDirectory else {
                throw SFTPError.typeMismatch(path: base)
            }
        }
        let names = try await io.run {
            try FileManager.default.contentsOfDirectory(atPath: localURL.path)
        }
        for name in names {
            _ = try validatedEntryName(name, in: localURL.path)
            let localChild = localURL.appendingPathComponent(name, isDirectory: false)
            let remoteChild = base == "/" ? "/" + name : base + "/" + name
            let isLink = await io.linkTarget(at: localChild)
            if let target = isLink, !options.followSymlinks {
                if (try? await stat(remoteChild)) != nil {
                    try await remove(remoteChild)
                }
                try await symlink(at: remoteChild, to: target)
                continue
            }
            let entry = try await io.run { try LocalMetadata.read(atPath: localChild.path) }
            let fileType = entry.type
            if fileType == FileAttributeType.typeDirectory.rawValue
                || (isLink != nil && fileType != FileAttributeType.typeRegular.rawValue)
            {
                try await uploadDirectory(
                    localURL: localChild, to: remoteChild, options: options,
                    progress: progress, depth: depth + 1
                )
            } else if fileType == FileAttributeType.typeRegular.rawValue
                || fileType == FileAttributeType.typeUnknown.rawValue
            {
                try await upload(
                    localURL: localChild, to: remoteChild, options: options,
                    progress: progress
                )
            } else {
                throw SFTPError.typeMismatch(path: localChild.path)
            }
            if options.preserveAttributes {
                try await setRemoteAttributes(at: remoteChild, from: entry)
            }
        }
        if options.preserveAttributes {
            let parent = try await io.run { try LocalMetadata.read(atPath: localURL.path) }
            try await setRemoteAttributes(at: base, from: parent)
        }
    }

    private func setRemoteAttributes(
        at remotePath: String, from metadata: LocalMetadata
    ) async throws {
        var attributes = SFTPAttributes()
        if let date = metadata.modificationDate {
            let time = UInt32(date.timeIntervalSince1970)
            attributes.accessedAt = time
            attributes.modifiedAt = time
        }
        if let permissions = metadata.permissions {
            attributes.permissions = permissions
        }
        guard attributes.modifiedAt != nil || attributes.permissions != nil else {
            return
        }
        try await setStat(remotePath, attributes: attributes)
    }

    nonisolated private static func replaceLocalItem(at target: URL, with temp: URL) throws {
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: target)
        }
    }

    nonisolated private static func applyLocalAttributes(
        at url: URL, from attributes: SFTPAttributes
    ) throws {
        var changes: [FileAttributeKey: Any] = [:]
        if let modifiedAt = attributes.modifiedAt {
            changes[.modificationDate] = Date(timeIntervalSince1970: TimeInterval(modifiedAt))
        }
        if let permissions = attributes.permissions {
            changes[.posixPermissions] = NSNumber(value: permissions & 0o7777)
        }
        guard !changes.isEmpty else {
            return
        }
        try FileManager.default.setAttributes(changes, ofItemAtPath: url.path)
    }

    nonisolated private static func normalizedRemoteDirectory(_ path: String) -> String {
        if path.count > 1, path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }
}

extension LocalIO {
    func linkTarget(at url: URL) async -> String? {
        try? await run {
            try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        }
    }
}

func removeLocalItem(at url: URL, io: LocalIO) async {
    if await io.fileExists(at: url) {
        try? await io.run { try FileManager.default.removeItem(at: url) }
    }
}
