import CTermosRouteTable
import Darwin

/// An entry of the kernel routing table.
public struct RouteTableEntry: Equatable, Sendable {
    public let network: IPNetwork
    public let flags: Int32
    public let gateway: GatewayAddress?
    /// The interface the entry sends through.
    public let interfaceName: String?

    public init(network: IPNetwork, flags: Int32, gateway: GatewayAddress?, interfaceName: String?) {
        self.network = network
        self.flags = flags
        self.gateway = gateway
        self.interfaceName = interfaceName
    }

    public var isStatic: Bool { flags & RTF_STATIC != 0 }
    /// Entries the kernel creates by itself, such as ARP and neighbour cache entries.
    public var isCloned: Bool { flags & (RTF_WASCLONED | RTF_LLINFO) != 0 && flags & RTF_STATIC == 0 }
    public var rejects: Bool { flags & (RTF_REJECT | RTF_BLACKHOLE) != 0 }
    public var isInterfaceScoped: Bool { flags & RTF_IFSCOPE != 0 }
    /// Entries for the Mac's own addresses and for broadcast and multicast groups.
    public var isAddressEntry: Bool { flags & (RTF_LOCAL | RTF_BROADCAST | RTF_MULTICAST) != 0 }
    /// A static route that passes traffic. Only such a route can be put back as it was after it
    /// was replaced, since `route add` makes static routes.
    public var isReplaceable: Bool { isStatic && !rejects }

    /// The target this entry sends to: its gateway, or else its interface.
    public var target: RouteTarget? {
        if flags & RTF_GATEWAY != 0, let gateway { return .gateway(gateway) }
        if let interfaceName, InterfaceName.isValid(interfaceName) { return .interface(interfaceName) }
        return nil
    }

    /// True when the entry sends where `target` says.
    public func matches(_ target: RouteTarget) -> Bool {
        switch target {
        case .interface(let name): flags & RTF_GATEWAY == 0 && interfaceName == name
        case .gateway(let gateway): flags & RTF_GATEWAY != 0 && self.gateway?.address == gateway.address
        }
    }
}

public struct RouteTableError: Error, Equatable, Sendable {
    public let code: Int32
}

/// Reads the routing table through a routing socket. Reading needs no privileges.
public enum RouteTable {
    /// The entry the kernel would use for traffic to `address`.
    public static func bestMatch(for address: IPAddress) throws(RouteTableError) -> RouteTableEntry? {
        try lookup(address, prefix: -1)
    }

    /// The entry for exactly `network`, if there is one.
    public static func exact(_ network: IPNetwork) throws(RouteTableError) -> RouteTableEntry? {
        try lookup(network.address, prefix: network.prefix)
    }

    /// Every entry of `family`, at most 4096.
    public static func entries(_ family: IPAddress.Family) throws(RouteTableError) -> [RouteTableEntry] {
        let capacity: Int32 = 4096
        var raw = [troute_entry](repeating: troute_entry(), count: Int(capacity))
        var count: Int32 = 0
        let status = raw.withUnsafeMutableBufferPointer { buffer in
            troute_dump(family.addressFamily, buffer.baseAddress, capacity, &count)
        }
        guard status == 0 else { throw RouteTableError(code: status) }
        return raw.prefix(Int(count)).compactMap { convert($0, family: family) }
    }

    private static func lookup(_ address: IPAddress, prefix: Int) throws(RouteTableError) -> RouteTableEntry? {
        var entry = troute_entry()
        var found: Int32 = 0
        let status = address.bytes.withUnsafeBufferPointer { buffer in
            troute_lookup(address.family.addressFamily, buffer.baseAddress, Int32(prefix), &entry, &found)
        }
        guard status == 0 else { throw RouteTableError(code: status) }
        guard found == 1 else { return nil }
        return convert(entry, family: address.family)
    }

    /// The entry a routing message reports: an `rt_msghdr` followed by its addresses.
    static func entry(message: [UInt8], family: IPAddress.Family) -> RouteTableEntry? {
        var entry = troute_entry()
        let parsed = message.withUnsafeBufferPointer { buffer in
            troute_parse(buffer.baseAddress, buffer.count, family.addressFamily, &entry)
        }
        return parsed == 1 ? convert(entry, family: family) : nil
    }

    private static func convert(_ entry: troute_entry, family: IPAddress.Family) -> RouteTableEntry? {
        let destinationBytes = withUnsafeBytes(of: entry.destination) { Array($0.prefix(family.byteCount)) }
        guard let destination = IPAddress(family: family, bytes: destinationBytes),
              let network = IPNetwork(address: destination.masked(to: Int(entry.prefix)), prefix: Int(entry.prefix)) else {
            return nil
        }
        let interfaceName = withUnsafeBytes(of: entry.interfaceName) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        var gateway: GatewayAddress?
        if entry.gatewayKind == TROUTE_GATEWAY_ADDRESS {
            let bytes = withUnsafeBytes(of: entry.gateway) { Array($0.prefix(family.byteCount)) }
            if let address = IPAddress(family: family, bytes: bytes) {
                var zone: String?
                if address.isIPv6LinkLocal, entry.gatewayScope != 0 {
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(entry.gatewayScope, &name) != nil {
                        zone = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    }
                }
                gateway = GatewayAddress(address: address, zone: zone)
            }
        }
        return RouteTableEntry(network: network, flags: entry.flags, gateway: gateway, interfaceName: interfaceName.isEmpty ? nil : interfaceName)
    }
}
