/// Finds the interface a saved choice means now. VPN interface names change between
/// connections, so the match goes by what identifies the interface and never guesses: the VPN
/// configuration, the service, the name of a Wi-Fi or Ethernet interface, or one of the
/// interface's own addresses. A shared subnet alone is not enough, since two VPNs often use the
/// same range; such an interface is only offered for the user to confirm.
public enum InterfaceMatcher {
    public enum Match: Equatable, Sendable {
        case found(NetworkInterface)
        case missing
        /// Several interfaces fit equally well; their names.
        case ambiguous([String])
        /// No interface is known to be the saved one, but these share one of its subnets. The
        /// user may confirm one, which saves it as a further identity.
        case unconfirmed([NetworkInterface])
    }

    public static func match(_ identity: InterfaceIdentity, in interfaces: [NetworkInterface]) -> Match {
        var offered: [NetworkInterface] = []
        for candidate in [identity] + identity.alternates {
            switch matchOne(candidate, in: interfaces) {
            case .found(let interface): return .found(interface)
            case .ambiguous(let names): return .ambiguous(names)
            case .unconfirmed(let list): offered += list.filter { item in !offered.contains { $0.name == item.name } }
            case .missing: continue
            }
        }
        return offered.isEmpty ? .missing : .unconfirmed(offered)
    }

    private static func matchOne(_ identity: InterfaceIdentity, in interfaces: [NetworkInterface]) -> Match {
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
        let sameKind = interfaces.filter { $0.kind == identity.kind }
        if !identity.addresses.isEmpty {
            let saved = Set(identity.addresses)
            let byAddress = sameKind.filter { !saved.isDisjoint(with: $0.addresses.map(\.address)) }
            if !byAddress.isEmpty { return result(byAddress) }
        }
        let savedNetworks = Set(identity.networks)
        let sharing = sameKind.filter { !savedNetworks.isDisjoint(with: $0.networks) }
        return sharing.isEmpty ? .missing : .unconfirmed(sharing)
    }

    private static func result(_ candidates: [NetworkInterface]) -> Match {
        switch candidates.count {
        case 0: .missing
        case 1: .found(candidates[0])
        default: .ambiguous(candidates.map(\.name).sorted())
        }
    }
}
