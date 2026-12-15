import TermosRouteCore

public enum RouteCommandError: Error, Equatable, Sendable {
    case exists
    case unreachable
    case notFound
    case failed

    /// The detail word of a `system` error in the helper protocol.
    public var detail: String {
        switch self {
        case .exists: "exists"
        case .unreachable: "unreachable"
        case .notFound: "not-found"
        case .failed: "failed"
        }
    }
}

/// Reads and changes the routing table for the helper.
public protocol RouteBackend: AnyObject {
    /// The entry for exactly `network`, or nil.
    func exactEntry(_ network: IPNetwork) -> RouteTableEntry?
    func add(_ network: IPNetwork, target: RouteTarget) throws(RouteCommandError)
    func delete(_ network: IPNetwork) throws(RouteCommandError)
    func interfaceExists(_ name: String) -> Bool
}
