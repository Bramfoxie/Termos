import Darwin
import Foundation

/// Runs blocking local file system calls on a private queue.
struct LocalIO: Sendable {
    private let queue = DispatchQueue(label: "com.termos.sftp.localio", qos: .utility)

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
}

final class LocalCreationMask: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: UInt32?

    var value: UInt32? { lock.withLock { cached } }

    func resolve(in directory: LocalDirectory) throws -> UInt32 {
        try lock.withLock {
            if let cached {
                return cached
            }
            let mask = try directory.creationMask()
            cached = mask
            return mask
        }
    }
}

func localFailure(_ path: String, _ code: Int32 = errno) -> SFTPError {
    .localFailure(path: path, code: code)
}

func synchronizeLocalFile(
    _ descriptor: Int32,
    path: String,
    fullDurability: Bool,
    fullSync: (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) },
    sync: (Int32) -> Int32 = fsync
) throws {
    if fullDurability, fullSync(descriptor) == 0 { return }
    guard sync(descriptor) == 0 else { throw localFailure(path) }
}

/// Seconds since the epoch limited to what the protocol can carry.
func clampedProtocolTime(_ seconds: Int) -> UInt32 {
    UInt32(clamping: max(0, seconds))
}

/// Identity of a file on this machine.
struct LocalFileID: Hashable, Sendable {
    var device: UInt64
    var inode: UInt64
}

/// The files a walk created and the directories it accepted.
/// A name that a later entry resolves to one of them is a collision, whatever
/// the volume's rules about case and Unicode make of the two names.
final class CreatedInodes: @unchecked Sendable {
    private let lock = NSLock()
    private var identities = Set<LocalFileID>()

    @discardableResult
    func insert(_ id: LocalFileID) -> Bool {
        lock.withLock { identities.insert(id).inserted }
    }

    func contains(_ id: LocalFileID) -> Bool {
        lock.withLock { identities.contains(id) }
    }
}

struct LocalStat: Sendable {
    var mode: UInt32
    var size: UInt64
    var modifiedAt: Int
    var accessedAt: Int
    var device: UInt64
    var inode: UInt64

    init(_ info: stat) {
        mode = UInt32(info.st_mode)
        size = UInt64(max(0, info.st_size))
        modifiedAt = Int(info.st_mtimespec.tv_sec)
        accessedAt = Int(info.st_atimespec.tv_sec)
        device = UInt64(bitPattern: Int64(info.st_dev))
        inode = UInt64(info.st_ino)
    }

    var id: LocalFileID { LocalFileID(device: device, inode: inode) }

    var isDirectory: Bool { mode & UInt32(S_IFMT) == UInt32(S_IFDIR) }
    var isRegularFile: Bool { mode & UInt32(S_IFMT) == UInt32(S_IFREG) }
    var isSymbolicLink: Bool { mode & UInt32(S_IFMT) == UInt32(S_IFLNK) }
}

/// A local name as bytes. Local names are UTF-8 on the volumes this app
/// writes to, but a remote name need not be.
private func withCName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
    var bytes = [CChar](repeating: 0, count: name.count + 1)
    for (index, byte) in name.enumerated() {
        bytes[index] = CChar(bitPattern: byte)
    }
    return try bytes.withUnsafeBufferPointer { try body($0.baseAddress!) }
}

private func displayName(_ name: Data) -> String {
    String(decoding: name, as: UTF8.self)
}

/// A local file with a descriptor that closes when the object goes away.
final class LocalFileHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    private var holdsExclusiveLock = false
    let path: String

    init(descriptor: Int32, path: String) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit {
        try? close()
    }

    private func fd() throws -> Int32 {
        let value = lock.withLock { descriptor }
        guard value >= 0 else {
            throw localFailure(path, EBADF)
        }
        return value
    }

    func stat() throws -> LocalStat {
        var info = Darwin.stat()
        guard fstat(try fd(), &info) == 0 else {
            throw localFailure(path)
        }
        return LocalStat(info)
    }

    func read(offset: UInt64, length: Int) throws -> Data {
        let descriptor = try fd()
        var buffer = Data(count: length)
        var filled = 0
        while filled < length {
            let count = buffer.withUnsafeMutableBytes { bytes in
                pread(descriptor, bytes.baseAddress!.advanced(by: filled), length - filled, off_t(offset + UInt64(filled)))
            }
            if count < 0 {
                if errno == EINTR {
                    continue
                }
                throw localFailure(path)
            }
            if count == 0 {
                break
            }
            filled += count
        }
        buffer.removeSubrange(filled..<buffer.count)
        return buffer
    }

    func write(offset: UInt64, data: Data) throws {
        let descriptor = try fd()
        var written = 0
        try data.withUnsafeBytes { bytes in
            while written < bytes.count {
                let count = pwrite(
                    descriptor, bytes.baseAddress!.advanced(by: written), bytes.count - written,
                    off_t(offset + UInt64(written))
                )
                if count < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw localFailure(path)
                }
                written += count
            }
        }
    }

    func truncate(to size: UInt64) throws {
        guard ftruncate(try fd(), off_t(size)) == 0 else {
            throw localFailure(path)
        }
    }

    func synchronize(fullDurability: Bool = false) throws {
        try synchronizeLocalFile(try fd(), path: path, fullDurability: fullDurability)
    }

    /// Takes an exclusive advisory lock without waiting. False when another
    /// open file description holds it. The lock lasts until close.
    func lockExclusively() throws -> Bool {
        try lock.withLock {
            guard descriptor >= 0 else { throw localFailure(path, EBADF) }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                holdsExclusiveLock = true
                return true
            }
            if errno == EWOULDBLOCK {
                return false
            }
            throw localFailure(path)
        }
    }

    func setPermissions(_ mode: UInt32) throws {
        guard fchmod(try fd(), mode_t(mode & 0o7777)) == 0 else {
            throw localFailure(path)
        }
    }

    func setTimes(accessed: Int, modified: Int) throws {
        var times = [timespec(tv_sec: accessed, tv_nsec: 0), timespec(tv_sec: modified, tv_nsec: 0)]
        guard futimens(try fd(), &times) == 0 else {
            throw localFailure(path)
        }
    }

    func close() throws {
        let (value, wasLocked) = lock.withLock {
            let previous = (descriptor, holdsExclusiveLock)
            descriptor = -1
            holdsExclusiveLock = false
            return previous
        }
        guard value >= 0 else { return }
        if wasLocked {
            // A subprocess can briefly inherit the open file description before exec.
            while flock(value, LOCK_UN) != 0 && errno == EINTR {}
        }
        if Darwin.close(value) != 0 {
            throw localFailure(path)
        }
    }
}

/// A local directory addressed by descriptor. Every name is resolved below
/// the descriptor without following a symbolic link in the last component,
/// so a link planted by an earlier entry cannot redirect a later write.
final class LocalDirectory: @unchecked Sendable {
    private let descriptor: Int32
    let path: String

    private init(descriptor: Int32, path: String) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit {
        Darwin.close(descriptor)
    }

    /// Opens the directory the user named. Links in the given path are
    /// followed, because the user chose the path.
    static func open(path: String) throws -> LocalDirectory {
        let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw localFailure(path)
        }
        return LocalDirectory(descriptor: descriptor, path: path)
    }

    static func openCreatingPrivateParents(
        path: String
    ) throws -> (directory: LocalDirectory, created: [LocalDirectory]) {
        do {
            return (try open(path: path), [])
        } catch SFTPError.localFailure(_, ENOENT) {
            let parentPath = (path as NSString).deletingLastPathComponent
            guard !parentPath.isEmpty, parentPath != path else {
                throw localFailure(path, ENOENT)
            }
            let (parent, created) = try openCreatingPrivateParents(path: parentPath)
            let name = Data((path as NSString).lastPathComponent.utf8)
            do {
                try parent.makeDirectory(name, mode: 0o700)
            } catch SFTPError.localFailure(_, EEXIST) {
                return (try parent.openDirectory(name, followLinks: true), created)
            }
            let directory = try parent.openDirectory(name)
            return (directory, created + [directory])
        }
    }

    private func childPath(_ name: Data) -> String {
        path.hasSuffix("/") ? path + displayName(name) : path + "/" + displayName(name)
    }

    func openDirectory(_ name: Data, followLinks: Bool = false) throws -> LocalDirectory {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (followLinks ? 0 : O_NOFOLLOW)
        let value = try withCName(name) { openat(descriptor, $0, flags) }
        guard value >= 0 else {
            throw localFailure(childPath(name))
        }
        return LocalDirectory(descriptor: value, path: childPath(name))
    }

    func makeDirectory(_ name: Data, mode: UInt32) throws {
        let result = try withCName(name) { mkdirat(descriptor, $0, mode_t(mode)) }
        guard result == 0 else {
            throw localFailure(childPath(name))
        }
    }

    /// Nil when the name does not exist. A symbolic link is reported as a
    /// link unless followLinks is set.
    func stat(_ name: Data, followLinks: Bool = false) throws -> LocalStat? {
        var info = Darwin.stat()
        let result = try withCName(name) {
            fstatat(descriptor, $0, &info, followLinks ? 0 : AT_SYMLINK_NOFOLLOW)
        }
        if result != 0 {
            if errno == ENOENT {
                return nil
            }
            throw localFailure(childPath(name))
        }
        return LocalStat(info)
    }

    func stat() throws -> LocalStat {
        var info = Darwin.stat()
        guard fstat(descriptor, &info) == 0 else {
            throw localFailure(path)
        }
        return LocalStat(info)
    }

    /// Opens a file below this directory. Create and truncate flags are the
    /// caller's. A link in the last component is refused unless followLinks.
    func openFile(
        _ name: Data, flags: Int32, mode: UInt32 = 0o600, followLinks: Bool = false
    ) throws -> LocalFileHandle {
        let all = flags | O_CLOEXEC | O_NONBLOCK | (followLinks ? 0 : O_NOFOLLOW)
        let value = try withCName(name) { openat(descriptor, $0, all, mode_t(mode)) }
        guard value >= 0 else {
            throw localFailure(childPath(name))
        }
        let current = fcntl(value, F_GETFL)
        _ = fcntl(value, F_SETFL, current & ~O_NONBLOCK)
        return LocalFileHandle(descriptor: value, path: childPath(name))
    }

    func createPrivateFile(_ name: Data) throws -> LocalFileHandle {
        let file = try openFile(name, flags: O_RDWR | O_CREAT | O_EXCL)
        do {
            try file.setPermissions(0o600)
            return file
        } catch {
            try? unlink(name)
            throw error
        }
    }

    /// The permission bits the process umask removes from new files here.
    /// A throwaway file created with every bit requested shows them, so the
    /// umask itself is never touched, which would be visible to other
    /// threads.
    func creationMask() throws -> UInt32 {
        let name = PartialName.random(for: Data("mask".utf8))
        let file = try openFile(name, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o777)
        try unlink(name)
        return 0o777 & ~(try file.stat().mode & 0o777)
    }

    func rename(from: Data, to: Data, replacing: Bool) throws {
        let result = try withCName(from) { source in
            try withCName(to) { target in
                replacing
                    ? renameat(descriptor, source, descriptor, target)
                    : renameatx_np(descriptor, source, descriptor, target, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else {
            if errno == EEXIST, !replacing {
                throw SFTPError.conflict(path: childPath(to))
            }
            throw localFailure(childPath(to))
        }
    }

    func unlink(_ name: Data) throws {
        let result = try withCName(name) { unlinkat(descriptor, $0, 0) }
        guard result == 0 else {
            throw localFailure(childPath(name))
        }
    }

    func removeDirectory(_ name: Data) throws {
        let result = try withCName(name) { unlinkat(descriptor, $0, AT_REMOVEDIR) }
        guard result == 0 else {
            throw localFailure(childPath(name))
        }
    }

    func makeSymlink(_ name: Data, target: Data) throws {
        let result = try withCName(target) { destination in
            try withCName(name) { symlinkat(destination, descriptor, $0) }
        }
        guard result == 0 else {
            throw localFailure(childPath(name))
        }
    }

    func readLink(_ name: Data) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = try withCName(name) { readlinkat(descriptor, $0, &buffer, buffer.count) }
        guard count >= 0 else {
            throw localFailure(childPath(name))
        }
        return Data(buffer[0..<count])
    }

    /// A reader over the names in this directory, which it holds open until
    /// it is closed or released.
    func nameReader() throws -> LocalNameReader {
        try LocalNameReader(directoryDescriptor: descriptor, path: path)
    }

    func setPermissions(_ mode: UInt32) throws {
        guard fchmod(descriptor, mode_t(mode & 0o7777)) == 0 else {
            throw localFailure(path)
        }
    }

    func setTimes(accessed: Int, modified: Int) throws {
        var times = [timespec(tv_sec: accessed, tv_nsec: 0), timespec(tv_sec: modified, tv_nsec: 0)]
        guard futimens(descriptor, &times) == 0 else {
            throw localFailure(path)
        }
    }

    /// Makes created, renamed and removed names durable.
    func synchronize() throws {
        try synchronizeLocalFile(descriptor, path: path, fullDurability: true)
    }
}

/// Reads the names of a directory in batches, so a directory of any size
/// needs memory for one batch only.
final class LocalNameReader: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: UnsafeMutablePointer<DIR>?
    let path: String

    init(directoryDescriptor: Int32, path: String) throws {
        self.path = path
        let copy = fcntl(directoryDescriptor, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else {
            throw localFailure(path)
        }
        guard let opened = fdopendir(copy) else {
            let code = errno
            Darwin.close(copy)
            throw localFailure(path, code)
        }
        rewinddir(opened)
        stream = opened
    }

    deinit {
        if let stream {
            closedir(stream)
        }
    }

    /// Up to limit names without "." and "..", in the order the volume
    /// lists them. Nil once the directory is exhausted or the reader closed.
    func nextBatch(limit: Int) throws -> [Data]? {
        try lock.withLock {
            guard let stream else {
                return nil
            }
            var names: [Data] = []
            while names.count < limit {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 {
                        throw localFailure(path)
                    }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: entry.pointee.d_name) { Data($0.prefix(length)) }
                if name == Data([0x2E]) || name == Data([0x2E, 0x2E]) {
                    continue
                }
                names.append(name)
            }
            return names.isEmpty ? nil : names
        }
    }

    func close() {
        lock.withLock {
            if let stream {
                closedir(stream)
                self.stream = nil
            }
        }
    }
}
