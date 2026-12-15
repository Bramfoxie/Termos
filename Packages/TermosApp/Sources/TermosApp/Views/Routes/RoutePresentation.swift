import Foundation
import TermosDesign
import TermosRoutes
import TermosStore

/// How a rule's live state reads on its card.
struct RouteStatusText: Equatable {
    var text: String
    var status: ConnectionStatus
    var detail: String?
    var isProblem = false
    var canReplace = false
    /// Interfaces the user may confirm as the rule's interface.
    var offers: [NetworkInterface] = []
}

@MainActor
enum RoutePresentation {
    static func symbol(_ route: NetworkRouteSnapshot) -> String {
        switch route.via {
        case .direct: return "arrow.up.forward"
        case .interface:
            switch route.interface.flatMap({ InterfaceKind(rawValue: $0.kind) }) {
            case .vpn: return "lock.shield"
            case .wifi: return "wifi"
            case .ethernet: return "cable.connector"
            case .other, nil: return "network"
            }
        }
    }

    static func destination(_ route: NetworkRouteSnapshot) -> String {
        switch route.destinationKind {
        case .host:
            let label = route.hostLabel ?? ""
            guard let address = route.hostAddress, !address.isEmpty, address != label else { return label }
            return "\(label) (\(address))"
        case .address:
            return route.address
        }
    }

    static func title(_ route: NetworkRouteSnapshot) -> String {
        route.name.isEmpty ? destination(route) : route.name
    }

    static func interfaceName(_ identity: InterfaceIdentity) -> String {
        if let display = identity.displayName, !display.isEmpty { return display }
        return identity.name
    }

    static func way(_ route: NetworkRouteSnapshot, _ l: Localizer) -> String {
        switch route.via {
        case .direct: return l(.routeDirect)
        case .interface:
            guard let saved = route.interface else { return l(.routeEditorChooseWay) }
            return interfaceName(RouteRules.identity(from: saved))
        }
    }

    static func kindName(_ kind: InterfaceKind, _ l: Localizer) -> String {
        switch kind {
        case .vpn: l(.routeInterfaceVPN)
        case .wifi: l(.routeInterfaceWiFi)
        case .ethernet: l(.routeInterfaceEthernet)
        case .other: l(.routeInterfaceOther)
        }
    }

    /// `Office VPN · VPN · utun4 · 10.8.0.2`, the way an interface is offered in the editor.
    static func describe(_ interface: NetworkInterface, _ l: Localizer) -> String {
        var parts: [String] = []
        if let display = interface.displayName, !display.isEmpty, display != interface.name { parts.append(display) }
        parts.append(kindName(interface.kind, l))
        parts.append(interface.name)
        if let address = interface.addresses.first { parts.append(address.address.description) }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// `utun6 (10.66.0.4)`: the name and first address of an interface offered for confirmation.
    static func offerName(_ interface: NetworkInterface) -> String {
        guard let address = interface.addresses.first else { return interface.name }
        return "\(interface.name) (\(address.address))"
    }

    static func policy(_ violation: RoutePolicy.Violation, _ l: Localizer) -> String {
        switch violation {
        case .defaultRoute: l(.routePolicyDefaultRoute)
        case .tooWide: l(.routePolicyTooWide)
        case .unspecified: l(.routePolicyUnspecified)
        case .loopback: l(.routePolicyLoopback)
        case .multicast: l(.routePolicyMulticast)
        case .linkLocal: l(.routePolicyLinkLocal)
        case .broadcast: l(.routePolicyBroadcast)
        case .reserved: l(.routePolicyReserved)
        }
    }

    static func target(_ target: RouteTarget) -> String {
        switch target {
        case .interface(let name): name
        case .gateway(let address): address.description
        }
    }

    static func status(_ status: RuleStatus?, route: NetworkRouteSnapshot, library: Library, _ l: Localizer) -> RouteStatusText {
        switch status ?? (route.enabled ? .inactive : .off) {
        case .off:
            return RouteStatusText(text: l(.routeStatusOff), status: .idle)
        case .inactive:
            return RouteStatusText(text: l(.routeStatusInactive), status: .idle)
        case .working:
            return RouteStatusText(text: l(.routeStatusWorking), status: .connecting)
        case .waitingForInterface(let match):
            let name = route.interface.map { interfaceName(RouteRules.identity(from: $0)) } ?? ""
            let detail: String = switch match {
            case .ambiguous(let names): l(.routeWaitingAmbiguous, name, names.formatted(.list(type: .and).locale(l.locale)))
            case .unconfirmed(let candidates):
                l(.routeWaitingUnconfirmed, name, candidates.map(offerName).formatted(.list(type: .or).locale(l.locale)))
            case .missing, .found: l(.routeWaitingInterface, name)
            }
            let offers: [NetworkInterface] = if case .unconfirmed(let candidates) = match { candidates } else { [] }
            return RouteStatusText(text: l(.routeStatusWaiting), status: .connecting, detail: detail, offers: offers)
        case .waitingForNetwork:
            return RouteStatusText(text: l(.routeStatusWaiting), status: .connecting, detail: l(.routeWaitingNetwork))
        case .duplicate(let other):
            let name = library.route(other).map(title) ?? ""
            return RouteStatusText(text: l(.routeStatusDuplicate), status: .failed, detail: l(.routeDuplicateDetail, name), isProblem: true)
        case .conflict(let existing, let replaceable):
            let detail = if replaceable {
                existing.map { l(.routeConflictDetail, target($0)) } ?? l(.routeConflictDetailUnknown)
            } else {
                existing.map { l(.routeConflictLockedDetail, target($0)) } ?? l(.routeConflictLockedDetailUnknown)
            }
            return RouteStatusText(text: l(.routeStatusConflict), status: .failed, detail: detail, isProblem: true, canReplace: replaceable)
        case .failed(let failure):
            return RouteStatusText(text: l(.routeStatusFailed), status: .failed, detail: describe(failure, l), isProblem: true)
        case .applied(let routes):
            return RouteStatusText(text: l(.routeStatusApplied), status: .connected, detail: appliedDetail(routes, l))
        case .partlyApplied(let routes, let unrouted):
            let parts = unrouted.map { part in
                let through = part.interfaceName ?? l(.routeAnotherInterface)
                return switch part.reason {
                case .familyNotCarried: l(.routePartlyFamily, part.network.description, through)
                case .noRouter: l(.routePartlyNoRouter, part.network.description, through)
                case .moreSpecificRoute: l(.routePartlyMoreSpecific, part.network.description, through)
                }
            }
            let detail = ([appliedDetail(routes, l).map { $0 + "." }].compactMap { $0 } + parts).joined(separator: " ")
            return RouteStatusText(text: l(.routeStatusPartlyApplied), status: .connecting, detail: detail, isProblem: true)
        }
    }

    private static func appliedDetail(_ routes: [AppliedRoute], _ l: Localizer) -> String? {
        let interfaces = Array(Set(routes.map(\.interfaceName))).sorted()
        if let gateway = routes.compactMap(\.gateway).first, interfaces.count == 1 {
            return l(.routeAppliedViaGateway, interfaces[0], gateway.description)
        }
        guard !interfaces.isEmpty else { return nil }
        return l(.routeAppliedVia, interfaces.formatted(.list(type: .and).locale(l.locale)))
    }

    static func describe(_ failure: RouteFailure, _ l: Localizer) -> String {
        switch failure {
        case .problem(.badAddress(let text)): l(.routeFailedAddress, text)
        case .problem(.forbidden(let violation)): policy(violation, l)
        case .problem(.unresolvable(let name)):
            name.isEmpty ? l(.routeFailedHostGone) : l(.routeFailedUnresolvable, name)
        case .problem(.familyNotCarried): l(.routeFailedFamily)
        case .helper(.noTarget, _): l(.routeFailedNoTarget)
        case .helper(.system, let detail): l(.routeFailedSystem, detail ?? "")
        case .helper(.limit, _): l(.routeFailedLimit)
        case .helper(.mismatch, _): l(.routeFailedMismatch)
        case .helper(.forbidden, let detail):
            detail.flatMap(RoutePolicy.Violation.init(rawValue:)).map { policy($0, l) } ?? l(.routeFailedOther, "forbidden")
        case .helper(let code, _): l(.routeFailedOther, code.rawValue)
        case .trafficElsewhere(let actual): l(.routeTrafficElsewhere, actual ?? l(.routeAnotherInterface))
        case .removedRepeatedly: l(.routeFailedRemovedRepeatedly)
        }
    }

    static func accessError(_ error: RouteLaunchError, _ l: Localizer) -> String {
        switch error {
        case .cancelled, .denied: l(.routesErrorDenied)
        case .helperUnavailable: l(.routesErrorHelperUnavailable)
        case .noAnswer: l(.routesErrorNoAnswer)
        case .failed(let code): l(.routesErrorFailed, Int(code))
        case .heldByAnotherInstance: l(.routesErrorOtherInstance)
        }
    }

    static func problem(_ problem: RouteEditorModel.DestinationProblem, _ l: Localizer) -> String {
        switch problem {
        case .empty: l(.routeEditorProblemEmpty)
        case .chooseHost: l(.routeEditorProblemChooseHost)
        case .entry(let text, .notAnAddress): l(.routeEditorProblemNotAddress, text)
        case .entry(let text, .badPrefix): l(.routeEditorProblemPrefix, text)
        case .entry(let text, .hostBitsSet(let suggestion)): l(.routeEditorProblemHostBits, text, suggestion.cidr)
        case .entry(let text, .forbidden(let violation)): "\(text): \(policy(violation, l))"
        }
    }
}
