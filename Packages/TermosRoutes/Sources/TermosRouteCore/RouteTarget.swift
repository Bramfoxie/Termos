/// Where a route sends its traffic.
public enum RouteTarget: Hashable, Sendable, CustomStringConvertible {
    /// Directly out of an interface, as `route add -interface` does.
    case interface(String)
    /// To a router.
    case gateway(GatewayAddress)

    /// `if:utun4` or `gw:192.0.2.1`, the form of the helper protocol.
    public var description: String {
        switch self {
        case .interface(let name): "if:\(name)"
        case .gateway(let gateway): "gw:\(gateway)"
        }
    }

    public init?(_ text: some StringProtocol) {
        if text.hasPrefix("if:") {
            let name = text.dropFirst(3)
            guard InterfaceName.isValid(name) else { return nil }
            self = .interface(String(name))
        } else if text.hasPrefix("gw:") {
            guard let gateway = GatewayAddress(text.dropFirst(3)), RoutePolicy.violation(forGateway: gateway) == nil else {
                return nil
            }
            self = .gateway(gateway)
        } else {
            return nil
        }
    }

    public func family(matches family: IPAddress.Family) -> Bool {
        switch self {
        case .interface: true
        case .gateway(let gateway): gateway.address.family == family
        }
    }
}
