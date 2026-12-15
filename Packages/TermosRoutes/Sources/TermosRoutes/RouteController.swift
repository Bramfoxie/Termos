import Foundation
import Observation
import TermosRouteCore

/// Whether routes are on for this run.
public enum RouteAccess: Sendable, Equatable {
    case off
    /// Waiting for the system password dialog or the helper.
    case starting
    case on
    /// Turning routes on failed; cancelling the dialog is not a failure and leaves `off`.
    case unavailable(RouteLaunchError)
    /// The helper went away while routes were on; its routes are gone.
    case ended
}

public struct AppliedRoute: Sendable, Equatable {
    public let network: IPNetwork
    public let interfaceName: String
    public let gateway: GatewayAddress?

    public init(network: IPNetwork, interfaceName: String, gateway: GatewayAddress?) {
        self.network = network
        self.interfaceName = interfaceName
        self.gateway = gateway
    }
}

public enum RouteFailure: Sendable, Equatable {
    case problem(RuleProblem)
    case helper(HelperErrorCode, detail: String?)
    /// The route is in the table, but a lookup sends the traffic through another interface.
    case trafficElsewhere(actual: String?)
    /// Something else kept removing the route soon after Termos added it, so Termos stopped
    /// adding it until the network changes.
    case removedRepeatedly
}

/// The live state of one rule.
public enum RuleStatus: Sendable, Equatable {
    case off
    /// The rule is on, but routes are not on for this run.
    case inactive
    case working
    case waitingForInterface(InterfaceMatcher.Match)
    case waitingForNetwork
    case duplicate(of: UUID)
    /// A route that Termos did not add has the destination; its target, and whether Replace may
    /// take its place. Only static routes can be replaced.
    case conflict(RouteTarget?, replaceable: Bool)
    case failed(RouteFailure)
    case applied([AppliedRoute])
    /// Some addresses are routed; the others get no route and their traffic goes elsewhere.
    case partlyApplied([AppliedRoute], unrouted: [UnroutedPart])
}

enum RouteOutcome: Sendable, Equatable {
    case added
    case conflict(RouteTarget?, replaceable: Bool)
    case failed(HelperErrorCode, String?)
    case elsewhere(String?)
    case removedRepeatedly
}

/// Keeps the routing table in line with the rules and the network. A password dialog appears
/// only from `turnOn`, which the app calls after a click; everything after that, including
/// changes after a VPN reconnects, goes through the running helper without asking again.
@MainActor
@Observable
public final class RouteController {
    public private(set) var access: RouteAccess = .off
    public private(set) var statuses: [UUID: RuleStatus] = [:]
    public private(set) var network: NetworkSnapshot = .empty

    @ObservationIgnored private let launcher: any RouteHelperLaunching
    @ObservationIgnored private let observer: any NetworkObserving
    @ObservationIgnored private let resolver: any HostResolving
    @ObservationIgnored private let lookup: any RouteLookup
    @ObservationIgnored private let lock: (any RouteHelperLock)?
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let lateResolve: Duration
    @ObservationIgnored private var rules: [RouteRule] = []
    @ObservationIgnored private var connection: (any RouteHelperConnecting)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var resolutions: [String: HostResolution] = [:]
    /// Names whose answer is shown until the next pass looks them up again.
    @ObservationIgnored private var staleNames: Set<String> = []
    @ObservationIgnored private var lateResolveTask: Task<Void, Never>?
    @ObservationIgnored private var outcomes: [IPNetwork: RouteOutcome] = [:]
    /// Parts of applied subnet routes that more specific routes send elsewhere.
    @ObservationIgnored private var shadowed: [IPNetwork: [UnroutedPart]] = [:]
    @ObservationIgnored private var plan = RoutePlan(desired: [], states: [:])
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var tableWatchTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var tableDebounceTask: Task<Void, Never>?
    /// When each held route was last found missing from the table, within `repeatWindow`.
    @ObservationIgnored private var removals: [IPNetwork: [ContinuousClock.Instant]] = [:]
    /// Routes that were removed too often; they are not added again before the network changes.
    @ObservationIgnored private var givenUp: Set<IPNetwork> = []
    /// The running pass. Passes run one at a time; a request during a pass runs another after it.
    @ObservationIgnored private var pass: Task<Void, Never>?
    @ObservationIgnored private var passID = 0
    @ObservationIgnored private var passRequested = false
    /// The removal of every route by `turnOff`, which `turnOn` and passes wait for.
    @ObservationIgnored private var withdrawal: Task<Void, Never>?

    public init(
        launcher: any RouteHelperLaunching,
        observer: any NetworkObserving,
        resolver: any HostResolving,
        lookup: any RouteLookup,
        debounce: Duration = .seconds(1),
        lateResolve: Duration = .seconds(5),
        lock: (any RouteHelperLock)? = nil
    ) {
        self.lock = lock
        self.launcher = launcher
        self.observer = observer
        self.resolver = resolver
        self.lookup = lookup
        self.debounce = debounce
        self.lateResolve = lateResolve
    }

    /// A route found missing more often than this within `repeatWindow` is not added again
    /// before the next network change, so Termos does not fight a VPN client that removes it.
    static let maxRepeats = 3
    static let repeatWindow: Duration = .seconds(60)

    /// Starts watching the network and the routing table. Never asks for a password.
    public func start() {
        guard watchTask == nil else { return }
        let changes = observer.changes()
        watchTask = Task { [weak self] in
            for await _ in changes {
                self?.networkChanged()
            }
        }
        let tableChanges = observer.tableChanges()
        tableWatchTask = Task { [weak self] in
            for await _ in tableChanges {
                self?.tableChanged()
            }
        }
        Task { await refreshNetwork() }
    }

    public func stop() {
        watchTask?.cancel()
        watchTask = nil
        tableWatchTask?.cancel()
        tableWatchTask = nil
        debounceTask?.cancel()
        tableDebounceTask?.cancel()
        lateResolveTask?.cancel()
    }

    /// The interfaces the user can choose from, VPNs first.
    public var interfaces: [NetworkInterface] {
        let order: [InterfaceKind] = [.vpn, .wifi, .ethernet, .other]
        return network.interfaces.sorted {
            (order.firstIndex(of: $0.kind) ?? 4, $0.name) < (order.firstIndex(of: $1.kind) ?? 4, $1.name)
        }
    }

    public func setRules(_ rules: [RouteRule]) {
        guard rules != self.rules else { return }
        self.rules = rules
        recompute()
        Task { await reconcile() }
    }

    /// The enabled rule other than `excluding` that sends one of `networks` another way.
    public func conflictingRule(networks: [IPNetwork], via: RouteRule.Via, excluding id: UUID?) -> UUID? {
        RoutePlanner.conflictingRule(networks: networks, via: via, excluding: id, among: rules, resolutions: resolutions)
    }

    /// Turns routes on for this run. The first call of a run shows the system password dialog;
    /// later calls reuse the running helper.
    public func turnOn(prompt: String) async {
        switch access {
        case .starting, .on: return
        case .off, .unavailable, .ended: break
        }
        if connection == nil {
            guard lock?.acquire() ?? true else {
                access = .unavailable(.heldByAnotherInstance)
                return
            }
            access = .starting
            do {
                let started = try await launcher.launch(prompt: prompt)
                generation += 1
                let current = generation
                started.onClose { [weak self] in
                    Task { @MainActor in self?.connectionClosed(generation: current) }
                }
                connection = started
            } catch .cancelled {
                lock?.release()
                if access == .starting { access = .off }
                return
            } catch {
                lock?.release()
                if access == .starting { access = .unavailable(error) }
                return
            }
            // Turned off while the dialog was open: the helper stays for a later turnOn.
            guard access == .starting else { return }
        }
        access = .on
        if let withdrawal { await withdrawal.value }
        guard access == .on else { return }
        staleNames = Set(resolutions.keys)
        await refreshNetwork()
        await reconcile()
    }

    /// Stops the running pass, waits for it, then removes every route. The helper stays for a
    /// later `turnOn` without a dialog. A route whose delete fails stays with the helper, which
    /// deletes it when it exits.
    public func turnOff() async {
        guard access == .on || access == .starting else {
            access = .off
            recompute()
            return
        }
        access = .off
        recompute()
        let running = pass
        running?.cancel()
        let previous = withdrawal
        let task = Task { [weak self] in
            await previous?.value
            await running?.value
            guard let self, let connection = self.connection, self.access != .on else { return }
            do {
                for route in try await connection.list() {
                    guard self.access != .on else { return }
                    try await connection.remove(route.network)
                }
            } catch {}
        }
        withdrawal = task
        await task.value
        if withdrawal == task { withdrawal = nil }
        if access != .on {
            outcomes.removeAll()
            shadowed.removeAll()
        }
        recompute()
    }

    func networkChanged() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            // Names may resolve differently on the new network.
            self.staleNames = Set(self.resolutions.keys)
            self.removals.removeAll()
            self.givenUp.removeAll()
            await self.refreshNetwork()
            await self.reconcile()
            self.resolveAgainLater()
        }
    }

    /// Looks every name up once more a little after a network change, when a VPN may have set
    /// its DNS servers only after its addresses.
    private func resolveAgainLater() {
        lateResolveTask?.cancel()
        lateResolveTask = Task { [weak self, lateResolve] in
            try? await Task.sleep(for: lateResolve)
            guard !Task.isCancelled, let self else { return }
            self.staleNames = Set(self.resolutions.keys)
            await self.reconcile()
        }
    }

    /// A route was added or removed without a change of interfaces, by a VPN client or by hand.
    func tableChanged() {
        tableDebounceTask?.cancel()
        tableDebounceTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            await self.reconcile()
        }
    }

    /// Notes that a held route was missing from the table. Returns true when it went missing too
    /// often and must not be added again before the network changes.
    private func noteRemoval(of network: IPNetwork) -> Bool {
        let now = ContinuousClock.now
        var times = (removals[network] ?? []).filter { now - $0 < Self.repeatWindow }
        times.append(now)
        removals[network] = times
        guard times.count > Self.maxRepeats else { return false }
        givenUp.insert(network)
        return true
    }

    func refreshNetwork() async {
        let snapshot = await observer.snapshot()
        if snapshot != network { network = snapshot }
        recompute()
    }

    private func connectionClosed(generation closed: Int) {
        guard closed == generation, connection != nil else { return }
        connection = nil
        lock?.release()
        outcomes.removeAll()
        shadowed.removeAll()
        if access == .on || access == .starting { access = .ended }
        recompute()
    }

    /// Runs a pass, or asks the running pass for one more, and returns when no pass runs.
    func reconcile() async {
        passRequested = true
        if let pass {
            await pass.value
            return
        }
        if let withdrawal { await withdrawal.value }
        if let pass {
            await pass.value
            return
        }
        passID += 1
        let id = passID
        let task = Task { [weak self] in
            guard let self else { return }
            while self.passRequested, !Task.isCancelled {
                self.passRequested = false
                await self.reconcileOnce()
            }
            if self.passID == id { self.pass = nil }
        }
        pass = task
        await task.value
    }

    /// True while routes are on and the pass was not stopped. Checked before every request to
    /// the helper, because `turnOff` may run while a pass waits.
    private var mayContinue: Bool {
        access == .on && !Task.isCancelled
    }

    private func reconcileOnce() async {
        guard access == .on, let connection else {
            recompute()
            return
        }
        await resolveHostNames()
        recompute()
        let desired = plan.desired
        do {
            guard mayContinue else { return }
            let owned = try await connection.list()
            let held = Dictionary(owned.map { ($0.network, $0) }, uniquingKeysWith: { first, _ in first })
            let changes = RoutePlanner.changes(desired: desired, owned: owned)
            for network in changes.remove {
                guard mayContinue else { return }
                try await connection.remove(network)
                outcomes[network] = nil
            }
            for route in changes.add {
                guard mayContinue else { return }
                if let current = held[route.network], current.target == route.target, !current.isPresent,
                   givenUp.contains(route.network) || noteRemoval(of: route.network) {
                    outcomes[route.network] = .removedRepeatedly
                    continue
                }
                switch try await connection.add(route.network, target: route.target, replace: route.replace) {
                case .added: outcomes[route.network] = .added
                case .conflict(let existing, let replaceable): outcomes[route.network] = .conflict(existing, replaceable: replaceable)
                case .failed(let code, let detail): outcomes[route.network] = .failed(code, detail)
                }
            }
            guard mayContinue else { return }
            let present = Set(try await connection.list().filter(\.isPresent).map(\.network))
            var tables: [IPAddress.Family: [RouteTableEntry]] = [:]
            shadowed.removeAll()
            for route in desired where present.contains(route.network) {
                let actual = lookup.bestMatch(route.network.address)?.interfaceName
                outcomes[route.network] = actual == route.interfaceName ? .added : .elsewhere(actual)
                guard !route.network.isHost else { continue }
                let family = route.network.family
                if tables[family] == nil { tables[family] = lookup.entries(family) }
                let parts = Self.moreSpecific(than: route, in: tables[family] ?? [])
                if !parts.isEmpty { shadowed[route.network] = parts }
            }
            let wanted = Set(desired.map(\.network))
            outcomes = outcomes.filter { wanted.contains($0.key) }
        } catch {
            // A closed channel reports through onClose.
        }
        recompute()
    }

    /// Looks up names without an answer, names that failed in an earlier pass and names marked
    /// stale. A stale answer stays visible until its new answer arrives.
    private func resolveHostNames() async {
        let names = RoutePlanner.hostNames(in: rules).filter { name in
            switch resolutions[name] {
            case nil, .failed: true
            case .pending: false
            case .resolved: staleNames.contains(name)
            }
        }
        guard !names.isEmpty else { return }
        for name in names where resolutions[name] != nil && resolutions[name] != .failed {
            staleNames.remove(name)
        }
        for name in names where resolutions[name] == nil || resolutions[name] == .failed {
            resolutions[name] = .pending
        }
        recompute()
        let resolver = self.resolver
        let results = await withTaskGroup(of: (String, [IPAddress]?).self) { group in
            for name in names {
                group.addTask { (name, await resolver.resolve(name)) }
            }
            var collected: [(String, [IPAddress]?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        guard !Task.isCancelled else {
            for name in names {
                if resolutions[name] == .pending { resolutions[name] = nil } else { staleNames.insert(name) }
            }
            return
        }
        for (name, addresses) in results {
            resolutions[name] = addresses.map { .resolved($0) } ?? .failed
        }
    }

    /// Entries inside the subnet of `route` that send their part through another interface.
    nonisolated static func moreSpecific(than route: DesiredRoute, in table: [RouteTableEntry]) -> [UnroutedPart] {
        table.filter { entry in
            entry.network.prefix > route.network.prefix && route.network.contains(entry.network.address)
                && !entry.isCloned && !entry.isAddressEntry && !entry.isInterfaceScoped
                && entry.interfaceName != route.interfaceName
        }
        .sorted { $0.network < $1.network }
        .map { UnroutedPart(network: $0.network, reason: .moreSpecificRoute, interfaceName: $0.interfaceName) }
    }

    private func recompute() {
        plan = RoutePlanner.plan(rules: rules, network: network, resolutions: resolutions)
        let lookup = self.lookup
        let next = Self.statuses(rules: rules, plan: plan, access: access, outcomes: outcomes, shadowed: shadowed) {
            lookup.bestMatch($0)?.interfaceName
        }
        if next != statuses { statuses = next }
    }

    /// `interfaceFor` names the interface that traffic to an address leaves through now.
    nonisolated static func statuses(
        rules: [RouteRule],
        plan: RoutePlan,
        access: RouteAccess,
        outcomes: [IPNetwork: RouteOutcome],
        shadowed: [IPNetwork: [UnroutedPart]] = [:],
        interfaceFor: (IPAddress) -> String? = { _ in nil }
    ) -> [UUID: RuleStatus] {
        var result: [UUID: RuleStatus] = [:]
        for rule in rules {
            guard rule.enabled else {
                result[rule.id] = .off
                continue
            }
            guard access == .on else {
                result[rule.id] = .inactive
                continue
            }
            switch plan.states[rule.id] ?? .off {
            case .off: result[rule.id] = .off
            case .resolving: result[rule.id] = .working
            case .waitingForInterface(let match): result[rule.id] = .waitingForInterface(match)
            case .waitingForNetwork: result[rule.id] = .waitingForNetwork
            case .duplicate(let other): result[rule.id] = .duplicate(of: other)
            case .invalid(let problem): result[rule.id] = .failed(.problem(problem))
            case .routes(let routes):
                let unrouted = (plan.unrouted[rule.id] ?? []).map { part in
                    var part = part
                    part.interfaceName = interfaceFor(part.network.address)
                    return part
                }
                let hidden = routes.flatMap { shadowed[$0.network] ?? [] }
                result[rule.id] = status(of: routes, unrouted: unrouted + hidden, outcomes: outcomes)
            }
        }
        return result
    }

    private nonisolated static func status(of routes: [DesiredRoute], unrouted: [UnroutedPart], outcomes: [IPNetwork: RouteOutcome]) -> RuleStatus {
        var applied: [AppliedRoute] = []
        var pending = false
        for route in routes {
            switch outcomes[route.network] {
            case nil:
                pending = true
            case .conflict(let existing, let replaceable):
                return .conflict(existing, replaceable: replaceable)
            case .failed(let code, let detail):
                return .failed(.helper(code, detail: detail))
            case .elsewhere(let actual):
                return .failed(.trafficElsewhere(actual: actual))
            case .removedRepeatedly:
                return .failed(.removedRepeatedly)
            case .added:
                let gateway: GatewayAddress? = if case .gateway(let address) = route.target { address } else { nil }
                applied.append(AppliedRoute(network: route.network, interfaceName: route.interfaceName, gateway: gateway))
            }
        }
        if pending { return .working }
        return unrouted.isEmpty ? .applied(applied) : .partlyApplied(applied, unrouted: unrouted)
    }
}
