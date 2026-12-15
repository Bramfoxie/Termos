import TermosRouteCore

/// The state of the helper: the routes it added, and for each the foreign route it replaced.
/// It answers protocol lines and withdraws its routes when told to.
public final class RouteHelper {
    public struct OwnedRoute: Equatable, Sendable {
        public let network: IPNetwork
        public let target: RouteTarget
        /// A static route that was in place before and is put back on withdrawal.
        public let displaced: RouteTarget?
    }

    private let backend: any RouteBackend
    public private(set) var owned: [OwnedRoute] = []

    public init(backend: any RouteBackend) {
        self.backend = backend
    }

    /// The answers to one request line.
    public func handle(line: String) -> [HelperResponse] {
        switch HelperRequest.parse(line) {
        case .failure(.malformed):
            return [.error(seq: 0, code: .malformed, detail: nil)]
        case .failure(.malformedRequest(let seq)):
            return [.error(seq: seq, code: .malformed, detail: nil)]
        case .failure(.forbidden(let seq, let violation)):
            return [.error(seq: seq, code: .forbidden, detail: violation.rawValue)]
        case .success(let request):
            return handle(request)
        }
    }

    func handle(_ request: HelperRequest) -> [HelperResponse] {
        switch request {
        case .ping(let seq):
            return [.ok(seq: seq, detail: nil)]
        case .list(let seq):
            return owned.map { .route(seq: seq, network: $0.network, target: $0.target, displaced: $0.displaced) }
                + [.ok(seq: seq, detail: nil)]
        case .remove(let seq, let network):
            if let index = owned.firstIndex(where: { $0.network == network }) {
                withdraw(owned.remove(at: index))
            }
            return [.ok(seq: seq, detail: nil)]
        case .add(let seq, let network, let target, let replace):
            return [add(seq: seq, network: network, target: target, replace: replace)]
        }
    }

    /// Removes every route the helper added and puts back what they replaced, newest first.
    public func withdrawAll() {
        while let route = owned.popLast() {
            withdraw(route)
        }
    }

    private func add(seq: Int, network: IPNetwork, target: RouteTarget, replace: Bool) -> HelperResponse {
        guard targetExists(target) else { return .error(seq: seq, code: .noTarget, detail: nil) }
        var displaced: RouteTarget?
        if let index = owned.firstIndex(where: { $0.network == network }) {
            let current = owned[index]
            if current.target == target, backend.exactEntry(network)?.matches(target) == true {
                return .ok(seq: seq, detail: interfaceDetail(network, target))
            }
            owned.remove(at: index)
            if backend.exactEntry(network)?.matches(current.target) == true {
                try? backend.delete(network)
            }
            displaced = current.displaced
        } else {
            guard owned.count < HelperProtocol.maxRoutes else { return .error(seq: seq, code: .limit, detail: nil) }
        }

        if let existing = backend.exactEntry(network) {
            if existing.isCloned {
                try? backend.delete(network)
            } else if replace, !existing.rejects, let existingTarget = existing.target {
                do {
                    try backend.delete(network)
                } catch {
                    restore(network, displaced)
                    return .error(seq: seq, code: .system, detail: error.detail)
                }
                displaced = existingTarget
            } else {
                restore(network, displaced)
                return .error(seq: seq, code: .conflict, detail: existing.target?.description)
            }
        }

        do {
            try backend.add(network, target: target)
        } catch {
            restore(network, displaced)
            return .error(seq: seq, code: .system, detail: error.detail)
        }
        guard let installed = backend.exactEntry(network), installed.matches(target) else {
            let actual = backend.exactEntry(network)
            if actual != nil { try? backend.delete(network) }
            restore(network, displaced)
            return .error(seq: seq, code: .mismatch, detail: actual?.target?.description)
        }
        owned.append(OwnedRoute(network: network, target: target, displaced: displaced))
        return .ok(seq: seq, detail: installed.interfaceName.flatMap { InterfaceName.isValid($0) ? $0 : nil })
    }

    private func withdraw(_ route: OwnedRoute) {
        if backend.exactEntry(route.network)?.matches(route.target) == true {
            try? backend.delete(route.network)
        }
        restore(route.network, route.displaced)
    }

    /// Puts back a replaced route when its interface or gateway is still there and the slot is free.
    private func restore(_ network: IPNetwork, _ displaced: RouteTarget?) {
        guard let displaced, targetExists(displaced), backend.exactEntry(network) == nil else { return }
        try? backend.add(network, target: displaced)
    }

    private func targetExists(_ target: RouteTarget) -> Bool {
        switch target {
        case .interface(let name): backend.interfaceExists(name)
        case .gateway(let gateway): gateway.zone.map(backend.interfaceExists) ?? true
        }
    }

    private func interfaceDetail(_ network: IPNetwork, _ target: RouteTarget) -> String? {
        backend.exactEntry(network)?.interfaceName.flatMap { InterfaceName.isValid($0) ? $0 : nil }
    }
}
