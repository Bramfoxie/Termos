import Foundation
import TermosCore

public struct SSHEndpoint: Sendable, Hashable {
    public var host: String
    public var port: Int
    public var username: String

    public init(host: String, port: Int = 22, username: String) {
        self.host = host
        self.port = port
        self.username = username
    }
}

public enum SSHCredential: Sendable {
    case password(String)
    case privateKey(pem: String, passphrase: String?)
    case agent
    case none
    case keyboardInteractive
    case privateKeyWithAdditionalAuthentication(
        pem: String, passphrase: String?, authentication: SSHAdditionalAuthentication)
    case agentWithAdditionalAuthentication(SSHAdditionalAuthentication)
}

/// Methods a server may request in the same handshake as public-key authentication.
public enum SSHAdditionalAuthentication: Sendable {
    /// Nil requests a password from the prompt handler.
    case password(String?)
    case keyboardInteractive
}

public struct SSHJumpHost: Sendable {
    public var endpoint: SSHEndpoint
    public var credentials: [SSHCredential]

    public init(endpoint: SSHEndpoint, credentials: [SSHCredential] = []) {
        self.endpoint = endpoint
        self.credentials = credentials
    }
}

public enum SSHPrompt: Sendable {
    case hostKeyUnknown(endpoint: SSHEndpoint, keyType: String, fingerprint: String)
    case hostKeyChanged(
        endpoint: SSHEndpoint, keyType: String, oldFingerprint: String?,
        newFingerprint: String)
    /// A password for one hop. `hop` is the position in the route, jump
    /// hosts first and the target last. `attempt` counts from 1 within one
    /// connection attempt; above 1 the server rejected the previous answer.
    /// Declining ends the attempt for this credential.
    case passwordAttempt(endpoint: SSHEndpoint, hop: Int, attempt: Int)
    /// The passphrase of a private key credential. `credential` is the
    /// key's index in the credentials passed for hop `hop`. `fingerprint`
    /// is the key's SHA256 fingerprint when the key file shows its public
    /// half without the passphrase, as OpenSSH format keys do.
    case keyPassphrase(endpoint: SSHEndpoint, hop: Int, credential: Int, fingerprint: String?)
    /// One keyboard-interactive challenge. `hop` is the position in the route,
    /// jump hosts first and the target last. `challenge` counts from 1 within
    /// one authentication attempt, across all prompts the server sends. The
    /// reply is always collected as hidden input, because OpenSSH askpass does
    /// not carry the server's echo flag.
    case keyboardInteractive(endpoint: SSHEndpoint, hop: Int, challenge: Int, text: String)
    case unknown(text: String)
}

public enum SSHPromptResponse: Sendable {
    case value(String)
    case accept
    case decline
}

/// Answers a prompt. Host key prompts accept only accept or decline;
/// any value answer counts as a decline. All other prompts take the
/// secret as value, or decline to answer with an empty reply.
public typealias SSHPromptHandler = @Sendable (SSHPrompt) async -> SSHPromptResponse

public struct ExecResult: Sendable {
    public var stdout: Data
    public var stderr: Data
    public var exitStatus: Int32

    public init(stdout: Data, stderr: Data, exitStatus: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitStatus = exitStatus
    }

    public var stdoutText: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrText: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

public enum SSHRemoteCommand {
    public static func quote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

public enum SSHDisconnectReason: Sendable, Equatable {
    case closed
    case cancelled
    case lost(SSHError)
}

public enum SSHConnectionState: Sendable, Equatable {
    case connecting
    case authenticating
    /// Sent by OpenSSHTransport after authenticating, once as each hop of
    /// the route starts, jump hosts first.
    case authenticatingHop(SSHHopProgress)
    case connected
    case disconnected(SSHDisconnectReason)
}

public struct SSHHopProgress: Sendable, Hashable {
    /// Position in the route from 0, jump hosts first and the target last.
    public var index: Int
    public var count: Int
    public var endpoint: SSHEndpoint

    public init(index: Int, count: Int, endpoint: SSHEndpoint) {
        self.index = index
        self.count = count
        self.endpoint = endpoint
    }
}

/// A local process that holds a port, as far as it can be found without
/// privileges: processes of other users are not visible.
public struct SSHPortHolder: Sendable, Hashable {
    public var pid: Int32
    public var processName: String

    public init(pid: Int32, processName: String) {
        self.pid = pid
        self.processName = processName
    }
}

public protocol SSHTransport: Sendable {
    func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection
    func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler,
        onProgress: @escaping @Sendable (SSHConnectionState) -> Void
    ) async throws -> any SSHConnection
}

extension SSHTransport {
    public func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler,
        onProgress: @escaping @Sendable (SSHConnectionState) -> Void
    ) async throws -> any SSHConnection {
        onProgress(.connecting)
        do {
            let connection = try await connect(
                to: endpoint, credentials: credentials, jumpHosts: jumpHosts, promptHandler: promptHandler)
            onProgress(.connected)
            return connection
        } catch {
            let failure = error as? SSHError ?? .unknown(text: "SSH connection failed")
            onProgress(.disconnected(
                Task.isCancelled || error is CancellationError || failure == .cancelled
                    ? .cancelled : .lost(failure)))
            throw error
        }
    }
}

public protocol SSHConnection: Sendable {
    /// Transitions are buffered, so subscribing right after a successful
    /// connect still replays connecting, authenticating, the hops and
    /// connected.
    /// Attach a single consumer; values are split across iterators.
    var state: AsyncStream<SSHConnectionState> { get }
    /// Runs command through the remote user's login shell. The command may
    /// span several lines; a NUL byte is rejected. Quote each literal
    /// argument with SSHRemoteCommand.quote. Never interpolate secrets into
    /// the string; pass them over stdin instead.
    func exec(_ command: String, stdin: Data?) async throws -> ExecResult
    /// The timeout includes queueing. Nil uses the connection default.
    /// Buffered output past the configured limit fails the exec.
    func exec(_ command: String, stdin: Data?, timeout: TimeInterval?) async throws -> ExecResult
    /// Starts command like exec but hands its streams to the caller instead
    /// of buffering them, so output of any size uses bounded memory. The
    /// command holds an exec slot until it ends. The default exec timeout
    /// limits admission only.
    func execStream(_ command: String) async throws -> any SSHExecStream
    /// Starts a named subsystem such as sftp. Uses the exec admission
    /// deadline and holds an exec slot until the channel ends.
    func openSubsystem(_ name: String) async throws -> any SSHSubsystemChannel
    func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell
    /// Starts listening and returns once the listener is confirmed: a local
    /// or dynamic listener is found on this Mac, and the server accepted a
    /// remote one. Fails with localPortInUse when another socket on this
    /// Mac holds the port, forwardFailed when the forward cannot listen,
    /// timedOut after the exec timeout, and execQueueFull when too many
    /// forward requests wait. A connection needs no shell or exec to carry
    /// forwards. Forwards end with the connection and are not restored.
    func addForward(_ forward: SSHPortForward) async throws -> SSHActiveForward
    /// Stops listening. Connections already accepted stay open. Returns
    /// at once when the forward is not active or the connection has ended.
    /// Requests for the same forward run in call order. Throws execQueueFull
    /// when too many requests are pending.
    func cancelForward(_ forward: SSHPortForward) async throws
    /// Forwards added and not cancelled, including failed requests whose
    /// listeners may still exist while cancellation is retried.
    /// Empty once the connection has ended.
    func activeForwards() async -> [SSHActiveForward]
    /// Idempotent. Yields disconnected once, then finishes the state stream.
    func close() async
}

extension SSHConnection {
    public func exec(_ command: String, stdin: Data?) async throws -> ExecResult {
        try await exec(command, stdin: stdin, timeout: nil)
    }

    public func execStream(_ command: String) async throws -> any SSHExecStream {
        throw SSHError.unknown(text: "Exec streaming unavailable")
    }
}

/// A running remote command. Nothing is buffered beyond the pipes, so a
/// command blocks once the caller stops reading; read both streams to their
/// end to let it finish.
public protocol SSHExecStream: Sendable {
    /// Next chunk of stdout, at most 64 KiB, or nil at end of stream. One
    /// read per stream may be in flight; a concurrent read throws.
    /// Cancelling a read fails that read only.
    func readStdout() async throws -> Data?
    /// Next chunk of stderr, with the same rules as readStdout.
    func readStderr() async throws -> Data?
    /// Writes all of data to the command's stdin. Concurrent writes run one
    /// after another. OpenSSH permits 64 waiting writes.
    func write(_ data: Data) async throws
    /// Closes stdin so the command sees end of input. A write in progress
    /// fails.
    func closeInput() async
    /// Waits for the command to end and returns its exit status. Fails with
    /// connectionLost when the transport went away, sessionFailed when the
    /// server refused the session, and cancelled after cancel. Cancelling
    /// the wait fails the wait only.
    func exitStatus() async throws -> Int32
    /// Ends the command and discards unread output. A published exit status
    /// remains available. Pending I/O and later I/O fail with cancelled.
    func cancel() async
}

public protocol SSHSubsystemChannel: Sendable {
    /// Reads at most 64 KiB, with one read in flight. Returns nil at output
    /// EOF even if the subsystem is still running. Cancelling a read leaves
    /// the channel open.
    func read() async throws -> Data?
    /// Concurrent writes run in order. OpenSSH permits 64 waiting writes.
    /// A cancelled write may have written part of its data.
    func write(_ data: Data) async throws
    /// The last bytes, at most 8 KiB, that the local ssh process wrote to
    /// stderr, such as a refused session. OpenSSH servers discard the
    /// stderr of subsystems. Complete after process exit and stderr drain.
    func diagnostics() async -> Data
    /// Waits for process exit and diagnostics. Throws sessionFailed on a
    /// nonzero exit, including a refused subsystem.
    func waitForExit() async throws
    /// Ends the subsystem and fails pending I/O with cancelled.
    func close() async
}

extension SSHSubsystemChannel {
    /// Transports without process status may return immediately.
    public func waitForExit() async throws {}
}

public protocol SSHShell: Sendable {
    /// Reads at most one bounded chunk from the PTY. Suspends while no
    /// input is available and returns nil once the shell has ended.
    /// Only one read may be in flight; concurrent reads throw.
    func read() async throws -> Data?
    /// Writes all of data. Concurrent writes run one after another and
    /// never interleave. OpenSSH permits 64 waiting writes.
    func write(_ data: Data) async throws
    func resize(cols: Int, rows: Int) async throws
    func close() async
    /// Returns -1 if the wait is cancelled. The shell continues running.
    func waitForExit() async -> Int32
    /// Waits like `waitForExit()` and tells how the shell ended, where the transport can.
    func waitForEnd() async -> SSHShellEnd
}

extension SSHShell {
    public func waitForEnd() async -> SSHShellEnd { .status(await waitForExit()) }
}

/// How a shell ended.
public enum SSHShellEnd: Sendable, Equatable {
    /// The remote shell reported this exit status.
    case exited(Int32)
    /// The channel closed without an exit status: a signal killed the remote shell, or the
    /// connection was lost. The two are told apart by whether the connection still answers.
    case terminated
    /// The transport can tell no more than the status of its local process. 255 and -1 do not
    /// say whether the remote shell exited or the connection dropped.
    case status(Int32)
}

public enum SSHError: Error, Sendable, Equatable {
    case connectionRefused(endpoint: SSHEndpoint)
    case timedOut(endpoint: SSHEndpoint)
    case dnsFailure(host: String)
    /// The server closed the connection before authentication, for example
    /// before or right after its banner.
    case connectionClosed(endpoint: SSHEndpoint)
    /// This Mac has no route to the host: the network or the host is unreachable or down.
    case networkUnreachable(endpoint: SSHEndpoint)
    /// The server refused every credential of the hop.
    case authenticationFailed(endpoint: SSHEndpoint)
    /// The server disconnected after reaching its limit of authentication attempts.
    case tooManyAuthenticationFailures(endpoint: SSHEndpoint)
    /// The server offers none of the methods the credentials of the hop
    /// use. `offered` lists the server's methods, such as publickey.
    case authenticationMethodsUnsupported(endpoint: SSHEndpoint, offered: [String])
    /// Jump host `jump` could not open a connection to the next hop `target`.
    case proxyFailed(jump: SSHEndpoint, target: SSHEndpoint)
    /// A local executable the transport needs is missing or not executable.
    case missingTool(path: String)
    /// A private key could not be loaded locally. The next credential is not tried.
    case keyLoadFailed(SSHKeyLoadFailure)
    /// An agent credential has no agent socket to use.
    case agentUnavailable
    case hostKeyRejected(endpoint: SSHEndpoint)
    case hostKeyChanged(endpoint: SSHEndpoint)
    case invalidTrustStore
    /// The host setting of a hop failed validation before connecting.
    case invalidHost
    /// The user name setting of a hop failed validation before connecting.
    case invalidUsername
    /// The port setting of a hop failed validation before connecting.
    case invalidPort
    case trustChangedDuringConnect
    case execQueueFull
    case forwardFailed(SSHForwardFailure)
    /// A local or dynamic forward cannot listen because another socket on
    /// this Mac holds its address and port. Has the code and message key of
    /// forwardFailed(.localPortInUse).
    case localPortInUse(port: Int, holder: SSHPortHolder?)
    /// The server refused or broke one session while the connection stayed up.
    case sessionFailed
    case connectionLost
    case cancelled
    case unknown(text: String)
}

public enum SSHKeyLoadFailure: String, Sendable, Equatable {
    /// The key text is not a private key ssh-add can read.
    case unreadableKey
    /// The passphrase did not decrypt the key.
    case wrongPassphrase
    /// The prompt handler gave no passphrase.
    case passphraseDeclined
    case timedOut
    /// The private agent did not start or refused the key.
    case agentFailed
}

extension SSHError: DomainError {
    public var code: String {
        switch self {
        case .connectionRefused: return "ssh.connectionRefused"
        case .timedOut: return "ssh.timedOut"
        case .dnsFailure: return "ssh.dnsFailure"
        case .connectionClosed: return "ssh.connectionClosed"
        case .networkUnreachable: return "ssh.networkUnreachable"
        case .authenticationFailed: return "ssh.authenticationFailed"
        case .tooManyAuthenticationFailures: return "ssh.tooManyAuthenticationFailures"
        case .authenticationMethodsUnsupported: return "ssh.authenticationMethodsUnsupported"
        case .proxyFailed: return "ssh.proxyFailed"
        case .missingTool: return "ssh.missingTool"
        case .keyLoadFailed(let reason): return "ssh.keyLoadFailed." + reason.rawValue
        case .agentUnavailable: return "ssh.agentUnavailable"
        case .hostKeyRejected: return "ssh.hostKeyRejected"
        case .hostKeyChanged: return "ssh.hostKeyChanged"
        case .invalidTrustStore: return "ssh.invalidTrustStore"
        case .invalidHost: return "ssh.invalidHost"
        case .invalidUsername: return "ssh.invalidUsername"
        case .invalidPort: return "ssh.invalidPort"
        case .trustChangedDuringConnect: return "ssh.trustChangedDuringConnect"
        case .execQueueFull: return "ssh.execQueueFull"
        case .forwardFailed(let reason): return "ssh.forwardFailed." + reason.rawValue
        case .localPortInUse: return "ssh.forwardFailed.localPortInUse"
        case .sessionFailed: return "ssh.sessionFailed"
        case .connectionLost: return "ssh.connectionLost"
        case .cancelled: return "ssh.cancelled"
        case .unknown: return "ssh.unknown"
        }
    }

    public var messageKey: String {
        switch self {
        case .connectionRefused: return "ssh.error.connectionRefused"
        case .timedOut: return "ssh.error.timedOut"
        case .dnsFailure: return "ssh.error.dnsFailure"
        case .connectionClosed: return "ssh.error.connectionClosed"
        case .networkUnreachable: return "ssh.error.networkUnreachable"
        case .authenticationFailed: return "ssh.error.authenticationFailed"
        case .tooManyAuthenticationFailures: return "ssh.error.tooManyAuthenticationFailures"
        case .authenticationMethodsUnsupported: return "ssh.error.authenticationMethodsUnsupported"
        case .proxyFailed: return "ssh.error.proxyFailed"
        case .missingTool: return "ssh.error.missingTool"
        case .keyLoadFailed(let reason): return "ssh.error.keyLoadFailed." + reason.rawValue
        case .agentUnavailable: return "ssh.error.agentUnavailable"
        case .hostKeyRejected: return "ssh.error.hostKeyRejected"
        case .hostKeyChanged: return "ssh.error.hostKeyChanged"
        case .invalidTrustStore: return "ssh.error.invalidTrustStore"
        case .invalidHost: return "ssh.error.invalidHost"
        case .invalidUsername: return "ssh.error.invalidUsername"
        case .invalidPort: return "ssh.error.invalidPort"
        case .trustChangedDuringConnect: return "ssh.error.trustChangedDuringConnect"
        case .execQueueFull: return "ssh.error.execQueueFull"
        case .forwardFailed(let reason): return "ssh.error.forwardFailed." + reason.rawValue
        case .localPortInUse: return "ssh.error.forwardFailed.localPortInUse"
        case .sessionFailed: return "ssh.error.sessionFailed"
        case .connectionLost: return "ssh.error.connectionLost"
        case .cancelled: return "ssh.error.cancelled"
        case .unknown: return "ssh.error.unknown"
        }
    }
}
