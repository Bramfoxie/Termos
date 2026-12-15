import Darwin
import Foundation
import SystemConfiguration
import TermosRouteCore

/// Reports the interfaces of this Mac and when they change.
public protocol NetworkObserving: Sendable {
    func snapshot() async -> NetworkSnapshot
    /// Yields whenever addresses, services, VPNs or DNS settings change. Bursts are not merged.
    func changes() -> AsyncStream<Void>
    /// Yields whenever a route is added, deleted or changed in the routing table, also without
    /// any change of interfaces. Bursts are not merged.
    func tableChanges() -> AsyncStream<Void>
}

extension NetworkObserving {
    public func tableChanges() -> AsyncStream<Void> { AsyncStream { _ in } }
}

/// Resolves host names to addresses; nil when the lookup failed. A cancelled caller gets nil at
/// once, without waiting for the lookup.
public protocol HostResolving: Sendable {
    func resolve(_ name: String) async -> [IPAddress]?
}

/// Read-only lookups in the routing table.
public protocol RouteLookup: Sendable {
    func bestMatch(_ address: IPAddress) -> RouteTableEntry?
    func exact(_ network: IPNetwork) -> RouteTableEntry?
    /// Every entry of `family`; empty when the table cannot be read.
    func entries(_ family: IPAddress.Family) -> [RouteTableEntry]
}

extension RouteLookup {
    public func entries(_ family: IPAddress.Family) -> [RouteTableEntry] { [] }
}

public struct SystemRouteLookup: RouteLookup {
    public init() {}
    public func bestMatch(_ address: IPAddress) -> RouteTableEntry? { try? RouteTable.bestMatch(for: address) }
    public func exact(_ network: IPNetwork) -> RouteTableEntry? { try? RouteTable.exact(network) }
    public func entries(_ family: IPAddress.Family) -> [RouteTableEntry] { (try? RouteTable.entries(family)) ?? [] }
}

public struct SystemHostResolver: HostResolving {
    public init() {}

    public func resolve(_ name: String) async -> [IPAddress]? {
        let answer = OneAnswer<[IPAddress]?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                // getaddrinfo cannot be interrupted; a cancelled caller stops waiting for it.
                Task.detached(priority: .utility) { answer.give(Self.lookup(name)) }
            }
        } onCancel: {
            answer.give(nil)
        }
    }

    static func lookup(_ name: String) -> [IPAddress]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var addresses: [IPAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if let address = info.pointee.ai_addr.flatMap(SystemNetworkObserver.address(from:)), !addresses.contains(address) {
                addresses.append(address)
            }
            cursor = info.pointee.ai_next
        }
        return addresses.isEmpty ? nil : addresses
    }
}

/// Hands the first value it is given to the continuation, whichever comes first.
final class OneAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var early: Value?
    private var done = false

    func wait(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        if done, let early {
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func give(_ value: Value) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            early = value
            lock.unlock()
        }
    }
}

/// Reads interfaces from `getifaddrs`, services and routers from the System Configuration
/// dynamic store, and VPN names from `scutil --nc`. Nothing here needs privileges.
public final class SystemNetworkObserver: NetworkObserving, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.termos.app.routes.network")

    public init() {}

    public func snapshot() async -> NetworkSnapshot {
        let vpns = await VPNDirectory.connected()
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.read(vpns: vpns)) }
        }
    }

    public func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let box = StoreBox(continuation: continuation)
            var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            let callback: SCDynamicStoreCallBack = { _, _, info in
                guard let info else { return }
                Unmanaged<StoreBox>.fromOpaque(info).takeUnretainedValue().continuation.yield()
            }
            guard let store = SCDynamicStoreCreate(nil, "Termos routes" as CFString, callback, &context) else {
                continuation.finish()
                return
            }
            SCDynamicStoreSetNotificationKeys(store, Self.watchedKeys as CFArray, Self.watchedPatterns as CFArray)
            SCDynamicStoreSetDispatchQueue(store, queue)
            box.store = store
            let queue = self.queue
            continuation.onTermination = { _ in
                queue.async {
                    if let store = box.store { SCDynamicStoreSetDispatchQueue(store, nil) }
                    box.store = nil
                }
            }
        }
    }

    public func tableChanges() -> AsyncStream<Void> {
        AsyncStream { continuation in
            // Reading a routing socket needs no privileges.
            let descriptor = socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC)
            guard descriptor >= 0 else {
                continuation.finish()
                return
            }
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            var buffer = [UInt8](repeating: 0, count: 2048)
            source.setEventHandler {
                while true {
                    let length = Darwin.read(descriptor, &buffer, buffer.count)
                    guard length > 0 else { break }
                    if Self.isTableChange(Array(buffer[0..<length])) { continuation.yield() }
                }
            }
            source.setCancelHandler { Darwin.close(descriptor) }
            source.resume()
            continuation.onTermination = { _ in source.cancel() }
        }
    }

    /// True for a message that adds, deletes or changes a route. Neighbour cache entries come and
    /// go with every device on the network and are left out.
    static func isTableChange(_ message: [UInt8]) -> Bool {
        guard message.count >= MemoryLayout<rt_msghdr>.size else { return false }
        let header = message.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
        guard header.rtm_version == RTM_VERSION else { return false }
        switch Int32(header.rtm_type) {
        case RTM_ADD, RTM_DELETE, RTM_CHANGE:
            return header.rtm_flags & (RTF_WASCLONED | RTF_LLINFO) == 0
        default:
            return false
        }
    }

    /// Addresses, services, VPNs and DNS settings: a VPN often sets its DNS servers a moment
    /// after its addresses, and host names may then resolve differently.
    static let watchedKeys = [
        "State:/Network/Global/IPv4", "State:/Network/Global/IPv6", "Setup:/Network/Global/IPv4", "State:/Network/Global/DNS",
    ]
    static let watchedPatterns = [
        "State:/Network/Service/[^/]+/IPv4", "State:/Network/Service/[^/]+/IPv6", "State:/Network/Service/[^/]+/VPN",
        "State:/Network/Service/[^/]+/DNS",
        "State:/Network/Interface/[^/]+/IPv4", "State:/Network/Interface/[^/]+/IPv6", "State:/Network/Interface/[^/]+/Link",
    ]

    private final class StoreBox: @unchecked Sendable {
        let continuation: AsyncStream<Void>.Continuation
        var store: SCDynamicStore?
        init(continuation: AsyncStream<Void>.Continuation) { self.continuation = continuation }
    }

    struct ServiceInfo {
        var id: String
        var interface: String
        var name: String?
        var hardware: String?
        var routerV4: String?
        var routerV6: String?
        var hasVPNState: Bool
    }

    static func read(vpns: [String: VPNDirectory.Entry]) -> NetworkSnapshot {
        let raw = interfaceAddresses()
        let store = SCDynamicStoreCreate(nil, "Termos routes" as CFString, nil, nil)
        var services: [String: ServiceInfo] = [:]
        var order: [String] = []
        if let store {
            for key in (SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv[46]" as CFString) as? [String]) ?? [] {
                let parts = key.split(separator: "/")
                guard parts.count == 5 else { continue }
                let id = String(parts[3])
                guard let value = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                      let interface = value["InterfaceName"] as? String, InterfaceName.isValid(interface) else { continue }
                var info = services[id] ?? ServiceInfo(id: id, interface: interface, hasVPNState: false)
                if parts[4] == "IPv4" { info.routerV4 = value["Router"] as? String } else { info.routerV6 = value["Router"] as? String }
                services[id] = info
            }
            for (id, var info) in services {
                let setup = SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(id)" as CFString) as? [String: Any]
                info.name = (setup?["UserDefinedName"] as? String).map(clean)
                let interface = SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(id)/Interface" as CFString) as? [String: Any]
                info.hardware = interface?["Hardware"] as? String ?? interface?["Type"] as? String
                info.hasVPNState = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(id)/VPN" as CFString) != nil
                services[id] = info
            }
            let global = SCDynamicStoreCopyValue(store, "Setup:/Network/Global/IPv4" as CFString) as? [String: Any]
            order = global?["ServiceOrder"] as? [String] ?? []
        }

        let vpnByInterface = Dictionary(vpns.values.map { ($0.interface, $0) }, uniquingKeysWith: { first, _ in first })
        var interfaces: [NetworkInterface] = []
        for (name, entry) in raw.sorted(by: { $0.key < $1.key }) {
            guard entry.isUp, !entry.isLoopback else { continue }
            let usable = entry.addresses.filter { !$0.address.isIPv6LinkLocal }
            guard !usable.isEmpty else { continue }
            let service = services.values.filter { $0.interface == name }.sorted { $0.id < $1.id }.first
            let vpn = vpnByInterface[name]
            let kind = Self.kind(name: name, hardware: service?.hardware, isVPN: vpn != nil || service?.hasVPNState == true)
            interfaces.append(NetworkInterface(
                name: name,
                kind: kind,
                isPointToPoint: entry.isPointToPoint,
                addresses: usable,
                serviceID: service?.id,
                vpnID: vpn?.id,
                displayName: vpn?.name ?? service?.name,
                routerV4: service?.routerV4.flatMap { GatewayAddress($0) },
                routerV6: service?.routerV6.flatMap { router in
                    guard let address = IPAddress(router) else { return nil }
                    return GatewayAddress(address: address, zone: address.isIPv6LinkLocal ? name : nil)
                }
            ))
        }
        let ranked = interfaces.filter { ($0.kind == .wifi || $0.kind == .ethernet) && ($0.routerV4 != nil || $0.routerV6 != nil) }
        let physical = ranked.min { lhs, rhs in
            (order.firstIndex(of: lhs.serviceID ?? "") ?? Int.max, lhs.name) < (order.firstIndex(of: rhs.serviceID ?? "") ?? Int.max, rhs.name)
        }
        return NetworkSnapshot(interfaces: interfaces, physical: physical)
    }

    static func kind(name: String, hardware: String?, isVPN: Bool) -> InterfaceKind {
        if isVPN || ["utun", "ipsec", "ppp", "tun", "tap", "wg"].contains(where: { name.hasPrefix($0) }) { return .vpn }
        switch hardware {
        case "AirPort", "IEEE80211": return .wifi
        case "Ethernet": return .ethernet
        default: return .other
        }
    }

    struct RawInterface {
        var isUp = false
        var isLoopback = false
        var isPointToPoint = false
        var addresses: [InterfaceAddress] = []
    }

    static func interfaceAddresses() -> [String: RawInterface] {
        var result: [String: RawInterface] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            cursor = item.pointee.ifa_next
            let name = String(cString: item.pointee.ifa_name)
            var entry = result[name] ?? RawInterface()
            let flags = Int32(item.pointee.ifa_flags)
            entry.isUp = flags & IFF_UP != 0 && flags & IFF_RUNNING != 0
            entry.isLoopback = flags & IFF_LOOPBACK != 0
            entry.isPointToPoint = flags & IFF_POINTOPOINT != 0
            if let address = item.pointee.ifa_addr.flatMap(address(from:)) {
                let prefix = item.pointee.ifa_netmask.flatMap(prefixLength(of:)) ?? address.family.bitCount
                entry.addresses.append(InterfaceAddress(address: address, prefix: prefix))
            }
            result[name] = entry
        }
        return result
    }

    static func address(from pointer: UnsafeMutablePointer<sockaddr>) -> IPAddress? {
        switch Int32(pointer.pointee.sa_family) {
        case AF_INET:
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                withUnsafeBytes(of: sin.pointee.sin_addr) { IPAddress(family: .v4, bytes: Array($0)) }
            }
        case AF_INET6:
            return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                var bytes = withUnsafeBytes(of: sin6.pointee.sin6_addr) { Array($0) }
                // Link-local addresses carry their scope in bytes 2 and 3 inside the kernel.
                if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { bytes[2] = 0; bytes[3] = 0 }
                return IPAddress(family: .v6, bytes: bytes)
            }
        default:
            return nil
        }
    }

    static func prefixLength(of pointer: UnsafeMutablePointer<sockaddr>) -> Int? {
        guard let mask = address(from: pointer) else {
            // Netmasks of IPv4 interfaces may come without a family.
            if pointer.pointee.sa_len >= 8 {
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    withUnsafeBytes(of: sin.pointee.sin_addr) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
                }
            }
            return nil
        }
        return mask.bytes.reduce(0) { $0 + $1.nonzeroBitCount }
    }

    static func clean(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
    }
}

/// Names and interfaces of connected VPN configurations, as `scutil --nc` reports them.
enum VPNDirectory {
    struct Entry: Equatable {
        let id: String
        let name: String
        let interface: String
    }

    static let scutil = "/usr/sbin/scutil"

    static func connected() async -> [String: Entry] {
        guard let list = await run(["--nc", "list"]) else { return [:] }
        var entries: [String: Entry] = [:]
        for (id, name) in parseList(list) {
            guard let status = await run(["--nc", "status", id]), let interface = parseInterface(status) else { continue }
            entries[id] = Entry(id: id, name: name, interface: interface)
        }
        return entries
    }

    /// Connected configurations from the output of `scutil --nc list`.
    static func parseList(_ output: String) -> [(id: String, name: String)] {
        output.split(separator: "\n").compactMap { line in
            guard line.contains("(Connected)") else { return nil }
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let id = fields.first(where: { $0.count == 36 && UUID(uuidString: String($0)) != nil }) else { return nil }
            guard let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close else { return nil }
            let name = SystemNetworkObserver.clean(String(line[line.index(after: open)..<close]))
            return name.isEmpty ? nil : (String(id), name)
        }
    }

    /// The `InterfaceName` of the IPv4 or IPv6 part of `scutil --nc status`.
    static func parseInterface(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "InterfaceName", InterfaceName.isValid(parts[1]) { return parts[1] }
        }
        return nil
    }

    private static func run(_ arguments: [String]) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: scutil)
            process.arguments = arguments
            process.environment = [:]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            // Read before waiting, so a full pipe cannot stall the process.
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: data.prefix(256 * 1024), as: UTF8.self)
        }.value
    }
}
