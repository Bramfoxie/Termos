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
    case password(endpoint: SSHEndpoint)
    case passphrase(keyDescription: String)
    case keyboardInteractive(endpoint: SSHEndpoint, text: String, echo: Bool)
    case unknown(text: String)
}

public enum SSHPromptResponse: Sendable {
    case value(String)
    case decline
}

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

public enum SSHDisconnectReason: Sendable, Equatable {
    case closed
    case cancelled
    case lost(SSHError)
}

public enum SSHConnectionState: Sendable, Equatable {
    case connecting
    case authenticating
    case connected
    case disconnected(SSHDisconnectReason)
}

public protocol SSHTransport: Sendable {
    func connect(
        to endpoint: SSHEndpoint,
        credentials: [SSHCredential],
        jumpHosts: [SSHJumpHost],
        promptHandler: @escaping SSHPromptHandler
    ) async throws -> any SSHConnection
}

public protocol SSHConnection: Sendable {
    var state: AsyncStream<SSHConnectionState> { get }
    func exec(_ command: String, stdin: Data?) async throws -> ExecResult
    func openShell(term: String, cols: Int, rows: Int) async throws -> any SSHShell
    func close() async
}

public protocol SSHShell: Sendable {
    var output: AsyncStream<Data> { get }
    func write(_ data: Data) async
    func resize(cols: Int, rows: Int) async
    func close() async
    func waitForExit() async -> Int32
}

public enum SSHError: Error, Sendable, Equatable {
    case connectionRefused(endpoint: SSHEndpoint)
    case timedOut(endpoint: SSHEndpoint)
    case dnsFailure(host: String)
    case authenticationFailed(endpoint: SSHEndpoint)
    case hostKeyRejected(endpoint: SSHEndpoint)
    case hostKeyChanged(endpoint: SSHEndpoint)
    case connectionLost
    case cancelled
    case unknown(text: String)
}

extension SSHError: DomainError {
    public var code: String {
        switch self {
        case .connectionRefused: return "ssh.connectionRefused"
        case .timedOut: return "ssh.timedOut"
        case .dnsFailure: return "ssh.dnsFailure"
        case .authenticationFailed: return "ssh.authenticationFailed"
        case .hostKeyRejected: return "ssh.hostKeyRejected"
        case .hostKeyChanged: return "ssh.hostKeyChanged"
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
        case .authenticationFailed: return "ssh.error.authenticationFailed"
        case .hostKeyRejected: return "ssh.error.hostKeyRejected"
        case .hostKeyChanged: return "ssh.error.hostKeyChanged"
        case .connectionLost: return "ssh.error.connectionLost"
        case .cancelled: return "ssh.error.cancelled"
        case .unknown: return "ssh.error.unknown"
        }
    }
}
