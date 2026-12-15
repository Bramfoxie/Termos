/// An address and a prefix length with every host bit zero.
public struct IPNetwork: Hashable, Sendable, CustomStringConvertible, Comparable {
    public enum ParseError: Error, Equatable, Sendable {
        case notAnAddress
        case badPrefix
        /// The address has bits set after the prefix; `suggestion` is the network it belongs to.
        case hostBitsSet(suggestion: IPNetwork)
    }

    public let address: IPAddress
    public let prefix: Int

    public init?(address: IPAddress, prefix: Int) {
        guard (0...address.family.bitCount).contains(prefix), address.masked(to: prefix) == address else { return nil }
        self.address = address
        self.prefix = prefix
    }

    /// A route to one address.
    public init(host address: IPAddress) {
        self.address = address
        self.prefix = address.family.bitCount
    }

    /// Parses `192.0.2.5`, `10.1.0.0/16`, `2001:db8::/48`. The prefix is decimal without
    /// leading zeros or sign.
    public static func parse(_ text: some StringProtocol) -> Result<IPNetwork, ParseError> {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let address = IPAddress(parts[0]) else { return .failure(.notAnAddress) }
        guard parts.count == 2 else { return .success(IPNetwork(host: address)) }
        let digits = parts[1]
        guard !digits.isEmpty, digits.count <= 3, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              digits == "0" || digits.first != "0",
              let prefix = Int(digits), prefix <= address.family.bitCount else {
            return .failure(.badPrefix)
        }
        guard let network = IPNetwork(address: address, prefix: prefix) else {
            return .failure(.hostBitsSet(suggestion: IPNetwork(address: address.masked(to: prefix), prefix: prefix)!))
        }
        return .success(network)
    }

    public init?(_ text: some StringProtocol) {
        guard case .success(let network) = Self.parse(text) else { return nil }
        self = network
    }

    public var family: IPAddress.Family { address.family }
    public var isHost: Bool { prefix == address.family.bitCount }

    /// `192.0.2.5` for a host, `10.1.0.0/16` for a network.
    public var description: String {
        isHost ? address.description : "\(address)/\(prefix)"
    }

    /// Always with the prefix, as the helper protocol writes networks.
    public var cidr: String { "\(address)/\(prefix)" }

    public func contains(_ other: IPAddress) -> Bool {
        other.family == family && other.masked(to: prefix) == address
    }

    /// True when the two networks share at least one address.
    public func overlaps(_ other: IPNetwork) -> Bool {
        guard other.family == family else { return false }
        let shorter = min(prefix, other.prefix)
        return address.masked(to: shorter) == other.address.masked(to: shorter)
    }

    public static func < (lhs: IPNetwork, rhs: IPNetwork) -> Bool {
        if lhs.family != rhs.family { return lhs.family == .v4 }
        if lhs.address.bytes != rhs.address.bytes { return lhs.address.bytes.lexicographicallyPrecedes(rhs.address.bytes) }
        return lhs.prefix < rhs.prefix
    }
}
