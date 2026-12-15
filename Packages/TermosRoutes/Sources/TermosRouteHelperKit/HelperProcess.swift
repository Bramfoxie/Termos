import Darwin

/// Process set-up of the root helper before it reads any input.
public enum HelperProcess {
    /// Makes the real user root as well, so processes of the user can no longer signal or
    /// trace the helper, closes every inherited descriptor except standard input and output,
    /// sends standard error to /dev/null and leaves the working directory.
    /// Returns false when the process is not running as root.
    public static func becomeRoot() -> Bool {
        guard geteuid() == 0, setuid(0) == 0, getuid() == 0 else { return false }
        return true
    }

    public static func closeInheritedDescriptors() {
        let devNull = open("/dev/null", O_WRONLY)
        if devNull >= 0 {
            dup2(devNull, 2)
            if devNull > 2 { close(devNull) }
        }
        let limit = min(Int32(getdtablesize()), 65_536)
        for descriptor in 3..<max(limit, 3) {
            close(descriptor)
        }
        umask(0o077)
        chdir("/")
    }
}
