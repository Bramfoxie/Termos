import Foundation
import TermosCore
import TermosSSH
import TermosStore

/// What a session or forward connects to: a saved host, or an address typed into quick connect.
public enum ConnectTarget: Sendable, Equatable, Hashable {
    case host(UUID)
    /// A nil user falls back to the local account name, as OpenSSH does.
    case address(host: String, port: Int, user: String?)
}

/// One SSH server on the way to the target, jump hosts first.
public struct RouteHop: Sendable, Equatable, Hashable {
    /// The host label, or the address for a quick connect target.
    public var name: String
    public var endpoint: SSHEndpoint
    public var hostID: UUID?
    /// Nil for a quick connect target.
    public var authMethod: HostAuthMethod?
    /// The shared key of a hop with method `.key`.
    public var keyID: UUID?

    public init(
        name: String, endpoint: SSHEndpoint, hostID: UUID? = nil, authMethod: HostAuthMethod? = nil,
        keyID: UUID? = nil
    ) {
        self.name = name
        self.endpoint = endpoint
        self.hostID = hostID
        self.authMethod = authMethod
        self.keyID = keyID
    }

    /// Where a password or passphrase typed for this hop is saved, or nil when it is not.
    public var passwordOwner: SecretOwner? {
        guard authMethod == .password, let hostID else { return nil }
        return .host(hostID)
    }

    public var passphraseOwner: SecretOwner? {
        guard authMethod == .key, let keyID else { return nil }
        return .key(keyID)
    }

    /// `user@host`, with the port when it is not 22.
    public var address: String {
        let host = endpoint.host.contains(":") && endpoint.port != 22 ? "[\(endpoint.host)]" : endpoint.host
        let base = endpoint.username.isEmpty ? host : "\(endpoint.username)@\(host)"
        return endpoint.port == 22 ? base : "\(base):\(endpoint.port)"
    }
}

/// The resolved path to a target. Two routes with equal keys share one SSH connection.
public struct ConnectionRoute: Sendable, Equatable {
    /// Jump hosts first, the target last. Never empty.
    public var hops: [RouteHop]

    public init(hops: [RouteHop]) {
        precondition(!hops.isEmpty, "A route has at least the target hop")
        self.hops = hops
    }

    public var target: RouteHop { hops[hops.count - 1] }
    public var jumps: ArraySlice<RouteHop> { hops.dropLast() }

    public var key: RouteKey {
        RouteKey(parts: hops.map {
            RouteKey.Part(
                endpoint: $0.endpoint, authMethod: $0.authMethod, keyID: $0.keyID,
                passwordHost: $0.authMethod == .password ? $0.hostID : nil)
        })
    }
}

/// The endpoints and logins of every hop. Sessions and forwards whose routes have the
/// same key use the same connection. A hop with a password names its host, because every host
/// has its own password.
public struct RouteKey: Sendable, Hashable {
    public struct Part: Sendable, Hashable {
        public var endpoint: SSHEndpoint
        public var authMethod: HostAuthMethod?
        public var keyID: UUID?
        public var passwordHost: UUID?
    }

    public var parts: [Part]
}

public enum ConnectPhase: Sendable, Equatable {
    case connecting
    case authenticating
}

/// How far a connection attempt has come.
public struct ConnectProgress: Sendable, Equatable {
    public var hops: [RouteHop]
    public var phase: ConnectPhase
    /// The hop the attempt works on, from the transport's hop progress or the last
    /// prompt. Nil until either names a hop.
    public var activeHop: Int?

    public init(hops: [RouteHop], phase: ConnectPhase = .connecting, activeHop: Int? = nil) {
        self.hops = hops
        self.phase = phase
        self.activeHop = activeHop
    }
}

/// A question the user answers before a connection can continue.
public enum SessionPrompt: Sendable, Equatable {
    case hostKeyUnknown(hop: RouteHop, keyType: String, fingerprint: String)
    case hostKeyChanged(hop: RouteHop, keyType: String, oldFingerprint: String?, newFingerprint: String)
    /// `canSave` is true when the hop's host can keep the answer. `attempt` counts
    /// from 1; above 1 the server rejected the previous password.
    case password(hop: RouteHop, canSave: Bool, attempt: Int = 1)
    /// An empty `keyDescription` means the key of the hop. `fingerprint` is
    /// the key's SHA256 fingerprint when the key file shows it without the passphrase.
    case passphrase(hop: RouteHop?, keyDescription: String, canSave: Bool, fingerprint: String? = nil)
    /// `challenge` counts from 1 within one authentication attempt.
    case keyboardInteractive(hop: RouteHop, challenge: Int, text: String)
    case other(text: String)

    public var isHostKey: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyChanged: true
        default: false
        }
    }
}

public enum PromptAnswer: Sendable, Equatable {
    /// Accepts a host key.
    case trust
    /// Declines a host key or a secret prompt.
    case reject
    /// A password, passphrase or challenge reply. With `save`, a password or passphrase is
    /// written to the hop's host or key once the connection succeeds.
    case secret(String, save: Bool)
}

extension PromptAnswer: CustomStringConvertible {
    public var description: String {
        switch self {
        case .trust: "trust"
        case .reject: "reject"
        case .secret(_, let save): "secret(<redacted>, save: \(save))"
        }
    }
}

/// Why a session or forward could not connect. Each case has a localization key.
public enum SessionFailure: Error, Sendable, Equatable {
    case ssh(SSHError)
    /// The saved host was deleted.
    case hostNotFound
    /// Jump hosts refer to each other in a loop.
    case jumpLoop
    /// The store or Keychain failed while reading a secret.
    case secretsUnavailable
    /// macOS did not allow Termos to read a saved secret. A retry asks again.
    case secretAccessDenied
    /// Reconnection stopped after the last allowed attempt.
    case reconnectGaveUp(SSHError)

    public var sshError: SSHError? {
        switch self {
        case .ssh(let error), .reconnectGaveUp(let error): error
        default: nil
        }
    }

    /// True for failures that a retry with the same credentials and trust cannot fix.
    public var needsUser: Bool {
        guard let error = sshError else { return true }
        return !ReconnectPolicy.isRetryable(error)
    }
}

extension SessionFailure: DomainError {
    public var code: String {
        switch self {
        case .ssh(let error): error.code
        case .hostNotFound: "session.hostNotFound"
        case .jumpLoop: "session.jumpLoop"
        case .secretsUnavailable: "session.secretsUnavailable"
        case .secretAccessDenied: "session.secretAccessDenied"
        case .reconnectGaveUp: "session.reconnectGaveUp"
        }
    }

    public var messageKey: String {
        switch self {
        case .ssh(let error): error.messageKey
        case .hostNotFound: "session.error.hostNotFound"
        case .jumpLoop: "session.error.jumpLoop"
        case .secretsUnavailable: "session.error.secretsUnavailable"
        case .secretAccessDenied: "session.error.secretAccessDenied"
        case .reconnectGaveUp: "session.error.reconnectGaveUp"
        }
    }
}

/// How a session that is no longer connected ended without an error.
public enum SessionEnd: Sendable, Equatable {
    /// The remote shell exited, for example after `exit`.
    case exited(status: Int32)
    /// Disconnected because the screen was locked.
    case screenLocked
    /// The user disconnected the session and kept its tab.
    case disconnected
}

public enum SessionState: Sendable, Equatable {
    case connecting(ConnectProgress)
    case waitingForUser(SessionPrompt, ConnectProgress)
    case connected
    /// `nextRetry` is nil while the attempt runs.
    case reconnecting(attempt: Int, nextRetry: Date?)
    case disconnected(SessionEnd)
    case failed(SessionFailure)

    /// True while the session holds or is getting a connection.
    public var isLive: Bool {
        switch self {
        case .connecting, .waitingForUser, .connected, .reconnecting: true
        case .disconnected, .failed: false
        }
    }
}
