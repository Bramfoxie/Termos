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
            return owned.map {
                .route(seq: seq, network: $0.network, target: $0.target, displaced: $0.displaced, present: isInstalled($0.network, $0.target))
            }
                + [.ok(seq: seq, detail: nil)]
        case .remove(let seq, let network):
            guard let index = owned.firstIndex(where: { $0.network == network }) else { return [.ok(seq: seq, detail: nil)] }
            if let error = withdraw(owned[index]) {
                return [.error(seq: seq, code: .system, detail: error.detail)]
            }
            owned.remove(at: index)
            return [.ok(seq: seq, detail: nil)]
        case .add(let seq, let network, let target, let replace):
            return [add(seq: seq, network: network, target: target, replace: replace)]
        }
    }

    /// Removes every route the helper added and puts back what they replaced, newest first.
    /// A route whose delete fails stays in `owned`.
    public func withdrawAll() {
        var kept: [OwnedRoute] = []
        while let route = owned.popLast() {
            if withdraw(route) != nil { kept.insert(route, at: 0) }
        }
        owned = kept
    }

    /// A static entry that already sends where Termos wants is taken over as Termos's own route
    /// and removed at withdrawal. Such entries are left by a helper that was killed or by a delete
    /// that failed; a foreign route with the same target is taken over the same way.
    private func add(seq: Int, network: IPNetwork, target: RouteTarget, replace: Bool) -> HelperResponse {
        guard targetExists(target) else { return .error(seq: seq, code: .noTarget, detail: nil) }
        var displaced: RouteTarget?
        if let index = owned.firstIndex(where: { $0.network == network }) {
            let current = owned[index]
            if current.target == target, isInstalled(network, target) {
                return .ok(seq: seq, detail: interfaceDetail(network))
            }
            if let error = withdrawEntry(network, current.target) {
                return .error(seq: seq, code: .system, detail: error.detail)
            }
            owned.remove(at: index)
            displaced = current.displaced
        } else {
            guard owned.count < HelperProtocol.maxRoutes else { return .error(seq: seq, code: .limit, detail: nil) }
        }

        if let existing = backend.exactEntry(network) {
            if existing.isCloned {
                try? backend.delete(network)
            } else if existing.matches(target), existing.isStatic, !existing.rejects {
                owned.append(OwnedRoute(network: network, target: target, displaced: displaced))
                return .ok(seq: seq, detail: interfaceDetail(network))
            } else if replace, existing.isReplaceable, let existingTarget = existing.target {
                do {
                    try backend.delete(network)
                } catch {
                    restore(network, displaced)
                    return .error(seq: seq, code: .system, detail: error.detail)
                }
                displaced = existingTarget
            } else {
                restore(network, displaced)
                let code: HelperErrorCode = existing.isReplaceable ? .conflict : .conflictLocked
                return .error(seq: seq, code: code, detail: existing.target?.description)
            }
        }

        do {
            try backend.add(network, target: target)
        } catch {
            // The kernel may have taken the route before the command failed or timed out.
            if withdrawEntry(network, target) != nil {
                owned.append(OwnedRoute(network: network, target: target, displaced: displaced))
            } else {
                restore(network, displaced)
            }
            return .error(seq: seq, code: .system, detail: error.detail)
        }
        guard isInstalled(network, target) else {
            // The entry in the slot now is not the one asked for and may belong to someone else.
            let actual = backend.exactEntry(network)
            restore(network, displaced)
            return .error(seq: seq, code: .mismatch, detail: actual?.target?.description)
        }
        owned.append(OwnedRoute(network: network, target: target, displaced: displaced))
        return .ok(seq: seq, detail: interfaceDetail(network))
    }

    /// Deletes the entry of a route and puts back what it replaced. Returns the error when the
    /// table still holds the entry afterwards.
    private func withdraw(_ route: OwnedRoute) -> RouteCommandError? {
        if let error = withdrawEntry(route.network, route.target) { return error }
        restore(route.network, route.displaced)
        return nil
    }

    /// Deletes the entry for `network` when it sends to `target`. Returns the error when the
    /// table still holds such an entry afterwards.
    private func withdrawEntry(_ network: IPNetwork, _ target: RouteTarget) -> RouteCommandError? {
        guard isInstalled(network, target) else { return nil }
        do {
            try backend.delete(network)
            return nil
        } catch {
            return isInstalled(network, target) ? error : nil
        }
    }

    private func isInstalled(_ network: IPNetwork, _ target: RouteTarget) -> Bool {
        backend.exactEntry(network)?.matches(target) == true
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

    private func interfaceDetail(_ network: IPNetwork) -> String? {
        backend.exactEntry(network)?.interfaceName.flatMap { InterfaceName.isValid($0) ? $0 : nil }
    }
}
