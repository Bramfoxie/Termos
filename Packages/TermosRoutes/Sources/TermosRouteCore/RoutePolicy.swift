/// Which destinations a route may have. The helper and the app apply the same rules, so the app
/// can show a refusal before it asks the helper.
public enum RoutePolicy {
    public enum Violation: String, Error, Sendable, Equatable {
        case defaultRoute = "default-route"
        case tooWide = "too-wide"
        case unspecified
        case loopback
        case multicast
        case linkLocal = "link-local"
        case broadcast
        case reserved
    }

    /// The widest IPv4 network a route may cover.
    public static let shortestIPv4Prefix = 8
    /// The widest IPv6 network a route may cover.
    public static let shortestIPv6Prefix = 16

    private static let forbiddenIPv4: [(String, Violation)] = [
        ("0.0.0.0/8", .unspecified),
        ("127.0.0.0/8", .loopback),
        ("169.254.0.0/16", .linkLocal),
        ("224.0.0.0/4", .multicast),
        ("255.255.255.255/32", .broadcast),
        ("240.0.0.0/4", .reserved),
    ]

    private static let forbiddenIPv6: [(String, Violation)] = [
        ("::/128", .unspecified),
        ("::1/128", .loopback),
        ("fe80::/10", .linkLocal),
        ("ff00::/8", .multicast),
        ("::ffff:0:0/96", .reserved),
    ]

    private static let forbidden: [(IPNetwork, Violation)] = (forbiddenIPv4 + forbiddenIPv6).map { (IPNetwork($0.0)!, $0.1) }

    /// Nil when a route to `network` is allowed.
    public static func violation(for network: IPNetwork) -> Violation? {
        if network.prefix == 0 { return .defaultRoute }
        let shortest = network.family == .v4 ? shortestIPv4Prefix : shortestIPv6Prefix
        if network.prefix < shortest { return .tooWide }
        for (range, violation) in forbidden where range.overlaps(network) {
            return violation
        }
        return nil
    }

    /// Nil when `gateway` may be the next hop of a route.
    public static func violation(forGateway gateway: GatewayAddress) -> Violation? {
        let host = IPNetwork(host: gateway.address)
        if gateway.address.isIPv6LinkLocal { return nil }
        return violation(for: host)
    }
}
