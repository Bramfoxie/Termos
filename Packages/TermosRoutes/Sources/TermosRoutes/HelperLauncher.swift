import CTermosRouteAuth
import Darwin
import Foundation
import Security

public enum RouteLaunchError: Error, Equatable, Sendable {
    /// The user closed the password dialog. Not an error to show.
    case cancelled
    /// The system refused the password or the account is not an administrator.
    case denied
    /// The helper is missing from the app bundle or has unsafe permissions.
    case helperUnavailable
    /// The helper started but did not answer.
    case noAnswer
    case failed(Int32)
}

/// Starts the route helper and returns the channel to it.
public protocol RouteHelperLaunching: Sendable {
    /// Must be called only after the user asked for it: it may show the system password dialog.
    func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting
}

/// Starts the helper as root through the system administrator dialog, in the app's name.
/// Nothing is installed: the helper lives as long as its channel to the app.
public struct AuthorizedHelperLauncher: RouteHelperLaunching {
    public let helperURL: URL
    public let iconURL: URL?

    public init(helperURL: URL, iconURL: URL? = nil) {
        self.helperURL = helperURL
        self.iconURL = iconURL
    }

    /// `Contents/Helpers/termos-route-helper` of `bundle`.
    public static func helperURL(in bundle: Bundle) -> URL {
        bundle.bundleURL.appendingPathComponent("Contents/Helpers/termos-route-helper")
    }

    public func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting {
        guard Self.isSafe(helperURL) else { throw .helperUnavailable }
        let path = helperURL.path
        let icon = iconURL?.path
        let (status, descriptor) = await Task.detached(priority: .userInitiated) { () -> (Int32, Int32) in
            var descriptor: Int32 = -1
            let status = termos_route_launch_privileged(path, prompt, icon, &descriptor)
            return (status, descriptor)
        }.value
        switch status {
        case errAuthorizationSuccess: break
        case errAuthorizationCanceled: throw .cancelled
        case errAuthorizationDenied, errAuthorizationInteractionNotAllowed: throw .denied
        default: throw .failed(status)
        }
        do {
            return try await HelperConnection.open(descriptor: descriptor)
        } catch {
            throw .noAnswer
        }
    }

    /// The helper runs as root, so it must be a regular file that only its owner, the user or
    /// root, can change, in a directory with the same property.
    static func isSafe(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0 else { return false }
        let owners: Set<uid_t> = [0, getuid()]
        guard owners.contains(info.st_uid), info.st_mode & 0o022 == 0 else { return false }
        var directory = stat()
        guard lstat(url.deletingLastPathComponent().path, &directory) == 0,
              owners.contains(directory.st_uid), directory.st_mode & 0o022 == 0 else { return false }
        return true
    }
}

/// Starts a helper executable as a child of this process without privileges, on a socket pair.
/// Tests use it with the fake helper.
public struct ProcessHelperLauncher: RouteHelperLaunching {
    public let executable: String
    public let arguments: [String]

    public init(executable: String, arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }

    public func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw .failed(errno) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pair[1], 0)
        posix_spawn_file_actions_adddup2(&actions, pair[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        Darwin.close(pair[1])
        guard status == 0 else {
            Darwin.close(pair[0])
            throw .helperUnavailable
        }
        _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
        do {
            return try await HelperConnection.open(descriptor: pair[0])
        } catch {
            throw .noAnswer
        }
    }
}
