import Foundation
import Synchronization

struct LeaseRecord: Codable {
    let directory: String
    let owner: ProcessIdentity
    let inode: ino_t
    var version = 1
}

final class RuntimeLease: Sendable {
    private struct Collision: Error {}
    let directory: String
    let descriptor: Int32
    private let inode: ino_t
    /// Every process group leader spawned under this lease that may still run.
    private let spawned = Mutex<[ProcessIdentity]>([])

    static func reserve(
        makePaths: () -> SSHConnectionPaths
    ) throws -> (SSHConnectionPaths, RuntimeLease) {
        for _ in 0..<8 {
            let paths = makePaths()
            do {
                return (paths, try RuntimeLease(directory: paths.directory))
            } catch is Collision {
                continue
            }
        }
        throw SSHError.unknown(text: "Cannot reserve SSH runtime")
    }

    init(directory: String) throws {
        let failure = SSHError.unknown(text: "Cannot reserve SSH runtime")
        let url = URL(fileURLWithPath: directory)
        let staging = url.deletingLastPathComponent().path + "/.pending-" + url.lastPathComponent
        guard mkdir(staging, 0o700) == 0 else {
            if errno == EEXIST { throw Collision() }
            throw failure
        }
        let path = staging + "/owner"
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        var reserved = false
        defer {
            if !reserved {
                if fd >= 0 {
                    unlink(path)
                    close(fd)
                }
                rmdir(staging)
            }
        }
        var info = stat()
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
            let owner = ProcessIdentity.lookup(getpid())
        else { throw failure }
        let marker = try JSONEncoder().encode(
            LeaseRecord(directory: directory, owner: owner, inode: info.st_ino))
        guard marker.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == marker.count
        else { throw failure }
        if renamex_np(staging, directory, UInt32(RENAME_EXCL)) != 0 {
            if errno == EEXIST { throw Collision() }
            throw failure
        }
        descriptor = fd
        self.directory = directory
        inode = info.st_ino
        reserved = true
    }

    func record(_ child: ProcessIdentity) throws {
        let file = URL(fileURLWithPath: directory + "/child-" + String(child.pid))
        try JSONEncoder().encode(child).write(to: file, options: .atomic)
    }

    /// Remembers a process group leader started in the directory, so
    /// killSpawned can end it even when its owner never stops it.
    func track(_ pid: pid_t) {
        guard let identity = ProcessIdentity.lookup(pid) else { return }
        spawned.withLock { list in
            list.removeAll { !$0.isAlive }
            list.append(identity)
        }
    }

    /// Sends SIGKILL to the group of every tracked leader that still runs.
    /// A leader that is gone is skipped: its group ID may belong to another
    /// process by now.
    func killSpawned() {
        for identity in spawned.withLock({ $0 }) where identity.isAlive {
            kill(-identity.pid, SIGKILL)
            kill(identity.pid, SIGKILL)
        }
    }

    /// Removes the directory now instead of when the last reference goes.
    /// Idempotent.
    func removeDirectory() {
        var info = stat()
        if lstat(directory + "/owner", &info) == 0, info.st_ino == inode {
            SSHStaleSweep.removeOwnedEntries(directory, marker: info)
        }
    }

    deinit {
        removeDirectory()
        close(descriptor)
    }
}

struct ProcessIdentity: Codable, Equatable, Sendable {
    let pid: pid_t
    let parent: pid_t
    let seconds: Int
    let micros: Int32

    /// Nil for a process that is exiting or already a zombie: it keeps its
    /// PID and start time until reaped but no longer serves anything.
    static func lookup(_ pid: pid_t) -> Self? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard pid > 1, sysctl(&mib, 4, &info, &size, nil, 0) == 0,
            size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid,
            info.kp_proc.p_stat != SZOMB, info.kp_proc.p_flag & P_WEXIT == 0
        else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Self(pid: pid, parent: info.kp_eproc.e_ppid, seconds: time.tv_sec, micros: time.tv_usec)
    }

    /// True while the recorded process runs. A recycled PID has another
    /// start time; the parent is ignored because reparenting changes it.
    var isProvenGone: Bool {
        guard pid > 1, seconds > 0, (0..<1_000_000).contains(micros) else { return false }
        if let current = Self.lookup(pid) {
            return current.seconds != seconds || current.micros != micros
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    var isAlive: Bool {
        guard let current = Self.lookup(pid) else { return false }
        return current.seconds == seconds && current.micros == micros
    }
}

enum SSHStaleSweep {
    static func sweep(stateDirectory: String) {
        guard SSHRuntimeValidation.isPrivate(stateDirectory),
            let names = try? FileManager.default.contentsOfDirectory(atPath: stateDirectory)
        else { return }
        for name in names {
            let prefix = ".pending-"
            let final = name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
            guard final.wholeMatch(of: /c-[A-Za-z0-9_-]{16}/) != nil else { continue }
            let directory = (stateDirectory as NSString).appendingPathComponent(name)
            let published = (stateDirectory as NSString).appendingPathComponent(final)
            guard SSHRuntimeValidation.isPrivate(directory) else { continue }
            let fd = open(directory + "/owner", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0,
                let (record, info) = readMarker(LeaseRecord.self, fd: fd),
                record.version == 1, record.directory == published, info.st_mode & 0o7777 == 0o600,
                record.inode == info.st_ino, record.owner.isProvenGone,
                let files = try? FileManager.default.contentsOfDirectory(atPath: directory),
                files.filter({ $0.hasPrefix("child-") }).allSatisfy({ file in
                    let fd = open(directory + "/" + file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard fd >= 0 else { return false }
                    defer { close(fd) }
                    guard let (child, _) = readMarker(ProcessIdentity.self, fd: fd),
                        file == "child-" + String(child.pid)
                    else { return false }
                    return child.isProvenGone
                })
            else { continue }
            removeOwnedEntries(directory, marker: info)
        }
    }

    static func removeOwnedEntries(_ directory: String, marker: stat) {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var current = stat()
        guard fstatat(fd, "owner", &current, AT_SYMLINK_NOFOLLOW) == 0,
            current.st_ino == marker.st_ino, current.st_dev == marker.st_dev,
            let files = try? FileManager.default.contentsOfDirectory(atPath: directory)
        else { return }
        let entries = files.filter { $0 != "owner" }
        guard entries.allSatisfy({ name in
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_uid == geteuid()
            else { return false }
            switch info.st_mode & S_IFMT {
            case S_IFSOCK:
                return name == "m" || name.wholeMatch(of: /[0-9]+|g-[A-Fa-f0-9]{8}|a-[A-Fa-f0-9-]{36}/) != nil
            case S_IFREG:
                return info.st_nlink == 1 && (name == "scfg"
                    || name.wholeMatch(of: /(?:m|[0-9]+)\.(?:cfg|pin|candidate)|child-[0-9]+|x-[A-Fa-f0-9-]{36}\.log/) != nil)
            default: return false
            }
        }) else {
            SSHDebugLog.record(.runtimePreserved)
            return
        }
        for name in entries where unlinkat(fd, name, 0) != 0 && errno != ENOENT { return }
        guard unlinkat(fd, "owner", 0) == 0 else { return }
        _ = rmdir(directory)
    }

    private static func readMarker<Record: Decodable>(_ type: Record.Type, fd: Int32) -> (Record, stat)? {
        var info = stat()
        var bytes = [UInt8](repeating: 0, count: 512)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1,
            info.st_size > 0, info.st_size < bytes.count,
            read(fd, &bytes, bytes.count) == info.st_size,
            let record = try? JSONDecoder().decode(type, from: Data(bytes.prefix(Int(info.st_size))))
        else { return nil }
        return (record, info)
    }
}
