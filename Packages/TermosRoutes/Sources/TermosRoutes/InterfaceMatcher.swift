/// Finds the interface a saved choice means now. VPN interface names change between
/// connections, so the match goes by what identifies the interface and never guesses.
public enum InterfaceMatcher {
    public enum Match: Equatable, Sendable {
        case found(NetworkInterface)
        case missing
        /// Several interfaces fit equally well; their names.
        case ambiguous([String])
    }

    public static func match(_ identity: InterfaceIdentity, in interfaces: [NetworkInterface]) -> Match {
        if let vpnID = identity.vpnID {
            // A VPN configuration keeps its identifier; when no interface has it, the VPN is not connected.
            return result(interfaces.filter { $0.vpnID == vpnID })
        }
        if let serviceID = identity.serviceID {
            let byService = interfaces.filter { $0.serviceID == serviceID }
            if !byService.isEmpty { return result(byService) }
        }
        if identity.kind.hasStableName {
            return result(interfaces.filter { $0.name == identity.name && $0.kind == identity.kind })
        }
        guard !identity.networks.isEmpty else { return .missing }
        let saved = Set(identity.networks)
        return result(interfaces.filter { !saved.isDisjoint(with: $0.networks) })
    }

    private static func result(_ candidates: [NetworkInterface]) -> Match {
        switch candidates.count {
        case 0: .missing
        case 1: .found(candidates[0])
        default: .ambiguous(candidates.map(\.name).sorted())
        }
    }
}
