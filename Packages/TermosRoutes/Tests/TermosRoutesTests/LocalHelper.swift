import Darwin
import Foundation
import RouteHelperTesting
import TermosRouteCore
import TermosRouteHelperKit
@testable import TermosRoutes

/// A helper in this process on a route table in memory, so a test can change the table behind
/// the helper's back. Every request goes through the protocol lines. Used from the main actor only.
final class LocalHelper: RouteHelperConnecting, RouteHelperLaunching, @unchecked Sendable {
    let backend = MemoryRouteBackend()
    lazy var helper = RouteHelper(backend: backend)
    private(set) var requests: [String] = []
    /// Runs before each request is answered, after the request was recorded.
    var beforeAnswer: ((String) async -> Void)?
    private var sequence = 0

    func launch(prompt: String) async throws(RouteLaunchError) -> any RouteHelperConnecting { self }

    private func send(_ make: (Int) -> HelperRequest) async -> [HelperResponse] {
        sequence += 1
        let line = make(sequence).line
        requests.append(line)
        await beforeAnswer?(line)
        return helper.handle(line: line).map { HelperResponse.parse($0.line)! }
    }

    func add(_ network: IPNetwork, target: RouteTarget, replace: Bool) async throws(HelperConnectionError) -> AddOutcome {
        try HelperConnection.addOutcome(await send { .add(seq: $0, network: network, target: target, replace: replace) })
    }

    func remove(_ network: IPNetwork) async throws(HelperConnectionError) -> Bool {
        try HelperConnection.removed(await send { .remove(seq: $0, network: network) })
    }

    func list() async throws(HelperConnectionError) -> [HelperRoute] {
        try HelperConnection.routes(await send { .list(seq: $0) })
    }

    private var closeHandlers: [@Sendable () -> Void] = []

    func onClose(_ handler: @escaping @Sendable () -> Void) { closeHandlers.append(handler) }

    /// Ends the helper as if its process exited.
    func close() {
        helper.withdrawAll()
        closeHandlers.forEach { $0() }
        closeHandlers.removeAll()
    }

    var adds: [String] { requests.filter { $0.hasPrefix("ADD") } }
}

/// A network that changes when the test says so.
final class SteerableNetwork: NetworkObserving, @unchecked Sendable {
    var value: NetworkSnapshot
    private let network: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)
    private let table: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)

    init(_ value: NetworkSnapshot) {
        self.value = value
        network = AsyncStream.makeStream()
        table = AsyncStream.makeStream()
    }

    func snapshot() async -> NetworkSnapshot { value }
    func changes() -> AsyncStream<Void> { network.stream }
    func tableChanges() -> AsyncStream<Void> { table.stream }
    func networkChanged() { network.continuation.yield() }
    func tableChanged() { table.continuation.yield() }
}

/// Answers from the memory table of `helper`: a held route sends where it says, anything else
/// goes through en0.
struct TableLookup: RouteLookup {
    let helper: LocalHelper
    func bestMatch(_ address: IPAddress) -> RouteTableEntry? {
        let entry = MainActor.assumeIsolated {
            helper.backend.entries.values.filter { $0.network.contains(address) }.max { $0.network.prefix < $1.network.prefix }
        }
        return entry ?? RouteTableEntry(network: IPNetwork(host: address), flags: RTF_UP, gateway: nil, interfaceName: "en0")
    }
    func exact(_ network: IPNetwork) -> RouteTableEntry? { MainActor.assumeIsolated { helper.backend.entries[network] } }
}

@MainActor
func waitUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 where !condition() {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
