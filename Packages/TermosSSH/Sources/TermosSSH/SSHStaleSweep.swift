import Foundation

struct LeaseRecord: Codable {
    let directory: String
    let owner: ProcessIdentity
    let inode: ino_t
}

final class RuntimeLease: Sendable {
    private struct Collision: Error {}
    private let directory: String
    let descriptor: Int32
    private let inode: ino_t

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
        guard mkdir(directory, 0o700) == 0 else {
            if errno == EEXIST { throw Collision() }
            throw failure
        }
        let path = directory + "/.owner"
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        var reserved = false
        defer {
            if !reserved {
                if fd >= 0 {
                    unlink(path)
                    close(fd)
                }
                rmdir(directory)
            }
        }
        var info = stat()
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
            let owner = ProcessIdentity.lookup(getpid())
        else { throw failure }
        let marker = try JSONEncoder().encode(
            LeaseRecord(directory: directory, owner: owner, inode: info.st_ino))
        guard marker.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == marker.count,
            renamex_np(path, directory + "/owner", UInt32(RENAME_EXCL)) == 0
        else {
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

    deinit {
        var info = stat()
        if lstat(directory + "/owner", &info) == 0, info.st_ino == inode {
            try? FileManager.default.removeItem(atPath: directory)
        }
        close(descriptor)
    }
}

struct ProcessIdentity: Codable, Equatable, Sendable {
    let pid: pid_t
    let parent: pid_t
    let seconds: Int
    let micros: Int32

    static func lookup(_ pid: pid_t) -> Self? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard pid > 1, sysctl(&mib, 4, &info, &size, nil, 0) == 0,
            size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid
        else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Self(pid: pid, parent: info.kp_eproc.e_ppid, seconds: time.tv_sec, micros: time.tv_usec)
    }
}

enum SSHStaleSweep {
    static func sweep(stateDirectory: String) {
        guard SSHRuntimeValidation.isPrivate(stateDirectory),
            let names = try? FileManager.default.contentsOfDirectory(atPath: stateDirectory)
        else { return }
        for name in names where name.hasPrefix("c-") && name.utf8.count == 18 {
            let directory = stateDirectory + "/" + name
            guard SSHRuntimeValidation.isPrivate(directory) else { continue }
            let path = directory + "/owner"
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0,
                let (record, info) = readMarker(LeaseRecord.self, fd: fd),
                record.directory == directory, record.inode == info.st_ino,
                record.owner.pid > 1, record.owner.seconds > 0, kill(record.owner.pid, 0) == -1,
                errno == ESRCH,
                let files = try? FileManager.default.contentsOfDirectory(atPath: directory),
                files.filter({ $0.hasPrefix("child-") }).allSatisfy({ file in
                    let marker = open(directory + "/" + file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard marker >= 0 else { return false }
                    defer { close(marker) }
                    guard let (child, _) = readMarker(ProcessIdentity.self, fd: marker),
                        child.pid > 1, child.seconds > 0, file == "child-" + String(child.pid)
                    else { return false }
                    return kill(child.pid, 0) == -1 && errno == ESRCH
                })
            else { continue }
            // Supervisors hold the lease until their children exit.
            try? FileManager.default.removeItem(atPath: directory)
        }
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
