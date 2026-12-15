import Foundation

extension StoreValidation {
    public static let maxRouteNameLength = 120
    /// Long enough for a full IPv6 address with a prefix length.
    public static let maxRouteAddressLength = 64
    /// `IFNAMSIZ` minus the terminating zero.
    public static let maxInterfaceNameLength = 15

    /// The name is optional; an empty name is kept as empty.
    public static func routeName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= maxRouteNameLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw StoreError.invalidRouteName
        }
        return trimmed
    }

    /// Checks the characters of an address or subnet. Whether it is a valid, routable network
    /// is decided by the route engine, which also knows the rules of the helper.
    public static func routeAddress(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF.:/")
        guard !trimmed.isEmpty, trimmed.count <= maxRouteAddressLength,
              trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw StoreError.invalidRouteDestination
        }
        return trimmed.lowercased()
    }

    public static let maxRouteInterfaceAlternates = 8

    public static func routeInterface(_ identity: RouteInterfaceIdentity) throws -> RouteInterfaceIdentity {
        var identity = try routeInterfaceFields(identity)
        guard identity.alternates.count <= maxRouteInterfaceAlternates,
              identity.alternates.allSatisfy(\.alternates.isEmpty) else {
            throw StoreError.invalidRouteInterface
        }
        identity.alternates = try identity.alternates.map(routeInterfaceFields)
        return identity
    }

    private static func routeInterfaceFields(_ identity: RouteInterfaceIdentity) throws -> RouteInterfaceIdentity {
        guard isInterfaceName(identity.name),
              identity.kind.count <= 16,
              (identity.serviceID?.count ?? 0) <= 128,
              (identity.vpnID?.count ?? 0) <= 128,
              (identity.displayName?.count ?? 0) <= 200,
              identity.networks.count <= 16,
              identity.addresses.count <= 16,
              identity.addresses.allSatisfy({ !$0.contains("/") }) else {
            throw StoreError.invalidRouteInterface
        }
        var identity = identity
        identity.networks = try identity.networks.map(routeAddress)
        identity.addresses = try identity.addresses.map(routeAddress)
        return identity
    }

    /// Lowercase letters followed by digits, as BSD interface names are.
    public static func isInterfaceName(_ name: String) -> Bool {
        guard (1...maxInterfaceNameLength).contains(name.utf8.count) else { return false }
        return name.utf8.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) }
            && name.utf8.first.map { (0x61...0x7a).contains($0) } == true
    }
}
