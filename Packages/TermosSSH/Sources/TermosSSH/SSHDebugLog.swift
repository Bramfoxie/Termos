import Foundation

enum SSHDebugLog {
    enum Event: String {
        case connected, failed, cancelled, runtimePreserved
    }

    static func record(
        _ event: Event, directory: String? = ProcessInfo.processInfo.environment["TERMOS_SSH_DEBUG_LOG"]
    ) {
        guard let directory, SSHRuntimeValidation.isPrivate(directory) else { return }
        let fd = open(
            directory + "/ssh-debug.log",
            O_APPEND | O_CREAT | O_NOFOLLOW | O_WRONLY | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let data = Data((event.rawValue + "\n").utf8)
        var info = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
            info.st_mode & 0o777 == 0o600, info.st_size + off_t(data.count) <= 65536
        else { return }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
    }
}
