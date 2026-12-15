import Darwin

/// An IPv4 or IPv6 address. Parsing accepts only the forms `inet_pton` accepts and stores
/// the bytes, so two spellings of one address compare equal.
public struct IPAddress: Hashable, Sendable, CustomStringConvertible {
    public enum Family: Int, Sendable, Hashable {
        case v4 = 4
        case v6 = 6

        public var bitCount: Int { self == .v4 ? 32 : 128 }
        public var byteCount: Int { self == .v4 ? 4 : 16 }
        var addressFamily: Int32 { self == .v4 ? AF_INET : AF_INET6 }
    }

    public let family: Family
    /// 4 or 16 bytes in network order.
    public let bytes: [UInt8]

    public init?(family: Family, bytes: [UInt8]) {
        guard bytes.count == family.byteCount else { return nil }
        self.family = family
        self.bytes = bytes
    }

    /// Parses a dotted IPv4 address or an IPv6 address without brackets, zone or prefix.
    public init?(_ text: some StringProtocol) {
        let string = String(text)
        guard !string.isEmpty, string.utf8.count <= 45,
              string.utf8.allSatisfy({ Self.isAddressCharacter($0) }) else { return nil }
        if string.contains(":") {
            var value = in6_addr()
            guard inet_pton(AF_INET6, string, &value) == 1 else { return nil }
            self.family = .v6
            self.bytes = withUnsafeBytes(of: &value) { Array($0) }
        } else {
            var value = in_addr()
            guard inet_pton(AF_INET, string, &value) == 1 else { return nil }
            self.family = .v4
            self.bytes = withUnsafeBytes(of: &value) { Array($0) }
            // inet_pton accepts leading zeros, which other tools read as octal.
            guard description == string else { return nil }
        }
    }

    public var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        var copy = bytes
        let result = copy.withUnsafeMutableBytes { raw in
            inet_ntop(family.addressFamily, raw.baseAddress, &buffer, socklen_t(buffer.count))
        }
        guard result != nil else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// True for fe80::/10.
    public var isIPv6LinkLocal: Bool {
        family == .v6 && bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
    }

    /// The address with every bit after `prefix` cleared.
    public func masked(to prefix: Int) -> IPAddress {
        var result = bytes
        for index in result.indices {
            let bitsBefore = index * 8
            if prefix >= bitsBefore + 8 { continue }
            let keep = max(0, prefix - bitsBefore)
            result[index] &= keep == 0 ? 0 : UInt8(truncatingIfNeeded: 0xff << (8 - keep))
        }
        return IPAddress(family: family, bytes: result)!
    }

    /// The address plus `offset`, wrapping within the family.
    public func adding(_ offset: UInt8) -> IPAddress {
        var result = bytes
        var carry = UInt16(offset)
        for index in result.indices.reversed() where carry > 0 {
            let sum = UInt16(result[index]) + carry
            result[index] = UInt8(truncatingIfNeeded: sum)
            carry = sum >> 8
        }
        return IPAddress(family: family, bytes: result)!
    }

    private static func isAddressCharacter(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) || (0x41...0x46).contains(byte)
            || byte == 0x2e || byte == 0x3a
    }
}

/// A gateway address. Link-local IPv6 gateways need the interface they are reached on.
public struct GatewayAddress: Hashable, Sendable, CustomStringConvertible {
    public let address: IPAddress
    /// The zone of a link-local IPv6 address, such as `en0`.
    public let zone: String?

    public init?(address: IPAddress, zone: String?) {
        if address.isIPv6LinkLocal {
            guard let zone, InterfaceName.isValid(zone) else { return nil }
        } else if zone != nil {
            return nil
        }
        self.address = address
        self.zone = zone
    }

    /// Parses `192.0.2.1`, `2001:db8::1` or `fe80::1%en0`.
    public init?(_ text: some StringProtocol) {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard let address = IPAddress(parts[0]) else { return nil }
        self.init(address: address, zone: parts.count == 2 ? String(parts[1]) : nil)
    }

    public var description: String {
        zone.map { "\(address)%\($0)" } ?? address.description
    }
}
