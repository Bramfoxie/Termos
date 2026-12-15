import Darwin
import TermosRouteCore
import TermosRouteHelperKit

/// A routing table in memory for tests. Every change is appended to `journal`, when given,
/// as `ADD <cidr> <target>` or `DEL <cidr>` and flushed to disk at once, so a test can read
/// what the helper did after the helper process died.
public final class MemoryRouteBackend: RouteBackend {
    public private(set) var entries: [IPNetwork: RouteTableEntry] = [:]
    public var interfaces: Set<String>
    /// Adding this network with this target fails with the error.
    public var failures: [IPNetwork: (target: RouteTarget, error: RouteCommandError)] = [:]
    /// The table reports this target for the network after an add, instead of the requested one.
    public var rewrites: [IPNetwork: RouteTarget] = [:]
    /// Adding this network installs the route and then fails with the error, as a command that
    /// timed out after the kernel took the route.
    public var failuresAfterInstall: [IPNetwork: RouteCommandError] = [:]
    /// Deleting this network fails and leaves the entry.
    public var failingDeletes: Set<IPNetwork> = []
    private let journal: Int32?

    public init(interfaces: Set<String> = ["en0", "utun4"], journal: Int32? = nil) {
        self.interfaces = interfaces
        self.journal = journal
    }

    /// A route that the helper did not add.
    public func seed(_ network: IPNetwork, target: RouteTarget, flags: Int32 = RTF_UP | RTF_STATIC) {
        entries[network] = Self.entry(network, target, flags: flags)
    }

    public func exactEntry(_ network: IPNetwork) -> RouteTableEntry? {
        entries[network]
    }

    public func add(_ network: IPNetwork, target: RouteTarget) throws(RouteCommandError) {
        if let failure = failures[network], failure.target == target { throw failure.error }
        guard entries[network] == nil else { throw .exists }
        if case .interface(let name) = target, !interfaces.contains(name) { throw .failed }
        entries[network] = Self.entry(network, rewrites[network] ?? target, flags: RTF_UP | RTF_STATIC)
        record("ADD \(network.cidr) \(target)")
        if let error = failuresAfterInstall[network] { throw error }
    }

    public func delete(_ network: IPNetwork) throws(RouteCommandError) {
        if failingDeletes.contains(network), entries[network] != nil { throw .failed }
        guard entries.removeValue(forKey: network) != nil else { throw .notFound }
        record("DEL \(network.cidr)")
    }

    public func interfaceExists(_ name: String) -> Bool {
        interfaces.contains(name)
    }

    public static func entry(_ network: IPNetwork, _ target: RouteTarget, flags: Int32) -> RouteTableEntry {
        switch target {
        case .interface(let name):
            RouteTableEntry(network: network, flags: flags, gateway: nil, interfaceName: name)
        case .gateway(let gateway):
            RouteTableEntry(network: network, flags: flags | RTF_GATEWAY, gateway: gateway, interfaceName: "en0")
        }
    }

    private func record(_ line: String) {
        guard let journal else { return }
        let bytes = Array((line + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(journal, $0.baseAddress, $0.count) }
        fsync(journal)
    }
}
