import Foundation
import TermosSession
import TermosStore

/// The hosts of a route at the moment an agent was admitted to it, target first. Agent
/// authority over a session or a forward lasts while the pin stays equal: a change of any
/// hop's endpoint, login, jump host or agent visibility revokes it.
struct AIRoutePin: Equatable, Sendable {
    struct Hop: Equatable, Sendable {
        var id: UUID
        var hostname: String
        var port: Int
        var username: String
        var authMethod: HostAuthMethod
        var keyID: UUID?
        var jumpHostID: UUID?
    }

    var hops: [Hop]

    var hostIDs: [UUID] { hops.map(\.id) }

    /// The pin of `hostID`'s route, or nil when a hop is missing, loops, or is hidden from agents.
    static func make(_ hostID: UUID, lookup: (UUID) -> HostSnapshot?) -> AIRoutePin? {
        var hops: [Hop] = []
        var seen: Set<UUID> = []
        var next: UUID? = hostID
        while let id = next {
            guard seen.insert(id).inserted, seen.count <= StoreRouteResolver.maximumJumps + 1,
                  let host = lookup(id), host.aiVisible else { return nil }
            hops.append(Hop(
                id: host.id, hostname: host.hostname, port: host.port, username: host.username,
                authMethod: host.authMethod, keyID: host.keyID, jumpHostID: host.jumpHostID))
            next = host.jumpHostID
        }
        return AIRoutePin(hops: hops)
    }

    static func make(_ hostID: UUID, in hosts: [HostSnapshot]) -> AIRoutePin? {
        let byID = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return make(hostID) { byID[$0] }
    }

    @StoreActor
    static func current(_ hostID: UUID, hosts: any HostRepository) -> AIRoutePin? {
        make(hostID) { try? hosts.get($0) }
    }

    /// The target host and the secrets of every hop, target first, read in one turn of the
    /// store. Nil when the route no longer matches `pin`.
    @StoreActor
    static func secrets(_ pin: AIRoutePin, hosts: any HostRepository) throws -> (HostSnapshot, [HostConnectionSecrets])? {
        guard let target = pin.hops.first, current(target.id, hosts: hosts) == pin else { return nil }
        let secrets = try pin.hops.map { try hosts.connectionSecrets(for: $0.id) }
        guard let host = secrets.first?.host else { return nil }
        return (host, secrets)
    }

    /// True when the resolved `route` goes through the pinned hosts and endpoints.
    func matches(_ route: ConnectionRoute) -> Bool {
        let resolved = Array(route.hops.reversed())
        guard resolved.count == hops.count else { return false }
        return zip(resolved, hops).allSatisfy { hop, pinned in
            hop.hostID == pinned.id && hop.endpoint.host == pinned.hostname && hop.endpoint.port == pinned.port
                && hop.authMethod == pinned.authMethod && hop.keyID == pinned.keyID
        }
    }

    /// Values to remove from agent output and logs: the saved password, passphrase and private
    /// key of every hop. A key is also matched line by line, as a remote file would print it.
    static func redactionValues(_ secrets: [HostConnectionSecrets]) -> [String] {
        var values: [String] = []
        for secret in secrets {
            values += [secret.password, secret.passphrase].compactMap { $0 }
            if let key = secret.privateKey {
                values.append(key)
                values += key.split(whereSeparator: \.isNewline).map(String.init)
                    .filter { $0.count >= 16 && !$0.hasPrefix("-----") }
            }
        }
        var seen: Set<String> = []
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

extension AIRoutePin {
    /// The target host and its current pin in one turn of the store.
    @StoreActor
    static func target(_ hostID: UUID, hosts: any HostRepository) -> (host: HostSnapshot, pin: AIRoutePin)? {
        guard let host = try? hosts.get(hostID), let pin = current(hostID, hosts: hosts) else { return nil }
        return (host, pin)
    }

    /// Redaction values for the current route of `hostID`, for logging work that never ran.
    @StoreActor
    static func redactionValues(hostID: UUID, hosts: any HostRepository) -> [String] {
        let ids = current(hostID, hosts: hosts)?.hostIDs ?? [hostID]
        return redactionValues(ids.compactMap { try? hosts.connectionSecrets(for: $0) })
    }
}
