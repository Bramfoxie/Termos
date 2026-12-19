import Foundation
import TermosSSH
import TermosStore

/// Turns targets into routes and hops into credentials.
public protocol RouteResolving: Sendable {
    func route(for target: ConnectTarget) async throws -> ConnectionRoute
    /// Reads secrets at the moment of use. Callers pass the result to the transport and do not keep it.
    func credentials(for hop: RouteHop) async throws -> [SSHCredential]
}

/// Resolves routes from the store. Jump hosts are followed through `jumpHostID`.
public struct StoreRouteResolver: RouteResolving {
    public static let maximumJumps = 8

    let hosts: any HostRepository
    /// The system agent socket, when one exists. Hosts with method `.ask` try it first.
    let agentSocket: String?
    let localUser: String

    public init(
        hosts: any HostRepository,
        agentSocket: String? = StoreRouteResolver.systemAgentSocket(),
        localUser: String = NSUserName()
    ) {
        self.hosts = hosts
        self.agentSocket = agentSocket
        self.localUser = localUser
    }

    /// `SSH_AUTH_SOCK` when it names an existing socket.
    public static func systemAgentSocket(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let path = environment["SSH_AUTH_SOCK"], path.hasPrefix("/") else { return nil }
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        return path
    }

    @StoreActor public func route(for target: ConnectTarget) throws -> ConnectionRoute {
        switch target {
        case .address(let host, let port, let user):
            let endpoint = SSHEndpoint(host: host, port: port, username: nonEmpty(user) ?? localUser)
            return ConnectionRoute(hops: [RouteHop(name: host, endpoint: endpoint)])
        case .host(let id):
            var hops: [RouteHop] = []
            var seen: Set<UUID> = []
            var next: UUID? = id
            while let current = next {
                guard seen.insert(current).inserted, seen.count <= Self.maximumJumps + 1 else {
                    throw SessionFailure.jumpLoop
                }
                let snapshot: HostSnapshot
                do {
                    snapshot = try hosts.get(current)
                } catch StoreError.recordNotFound {
                    throw SessionFailure.hostNotFound
                } catch {
                    throw SessionFailure.secretsUnavailable
                }
                hops.insert(hop(for: snapshot), at: 0)
                next = snapshot.jumpHostID
            }
            return ConnectionRoute(hops: hops)
        }
    }

    @StoreActor private func hop(for host: HostSnapshot) -> RouteHop {
        let username = nonEmpty(host.username.trimmingCharacters(in: .whitespacesAndNewlines)) ?? localUser
        return RouteHop(
            name: host.label.isEmpty ? host.hostname : host.label,
            endpoint: SSHEndpoint(host: host.hostname, port: host.port, username: username),
            hostID: host.id,
            authMethod: host.authMethod,
            keyID: host.keyID)
    }

    @StoreActor public func credentials(for hop: RouteHop) throws -> [SSHCredential] {
        let agent: [SSHCredential] = agentSocket == nil ? [] : [.agent]
        guard let hostID = hop.hostID else {
            return agent + [.none]
        }
        let secrets: HostConnectionSecrets
        do {
            let current = self.hop(for: try hosts.get(hostID))
            guard current.endpoint == hop.endpoint, current.authMethod == hop.authMethod,
                  current.keyID == hop.keyID else { throw SessionFailure.secretsUnavailable }
            secrets = try hosts.connectionSecrets(for: hostID)
        } catch StoreError.recordNotFound {
            throw SessionFailure.hostNotFound
        } catch StoreError.secretAccessDenied {
            throw SessionFailure.secretAccessDenied
        } catch let failure as SessionFailure {
            throw failure
        } catch {
            throw SessionFailure.secretsUnavailable
        }
        return Self.credentials(method: hop.authMethod ?? .ask, secrets: secrets, agentAvailable: agentSocket != nil)
    }

    /// The credentials to try for a login method, in order. Saved secrets come first; when they
    /// are missing or rejected, the prompt handler is asked.
    static func credentials(method: HostAuthMethod, secrets: HostConnectionSecrets, agentAvailable: Bool)
        -> [SSHCredential]
    {
        switch method {
        case .password:
            if let password = secrets.password, !password.isEmpty {
                return [.password(password), .none]
            }
            return [.none]
        case .key:
            guard let pem = secrets.privateKey, !pem.isEmpty else { return [.none] }
            let passphrase = secrets.passphrase.flatMap { $0.isEmpty ? nil : $0 }
            return [
                .privateKeyWithAdditionalAuthentication(pem: pem, passphrase: passphrase, authentication: .password(nil)),
                .privateKeyWithAdditionalAuthentication(
                    pem: pem, passphrase: passphrase, authentication: .keyboardInteractive),
            ]
        case .agent:
            return [.agentWithAdditionalAuthentication(.password(nil)), .agentWithAdditionalAuthentication(.keyboardInteractive)]
        case .ask:
            return (agentAvailable ? [.agent] : []) + [.none]
        }
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}
