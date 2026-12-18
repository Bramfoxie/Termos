import Foundation

/// Forwards of one connection. Requests for the same forward run one after
/// another in call order; requests for different forwards run concurrently
/// up to the gate's capacity.
final class ForwardRegistry: @unchecked Sendable {
    typealias ControlHook = @Sendable (
        [String], @Sendable () async throws -> CompletedProcess
    ) async throws -> CompletedProcess

    let gate = AsyncGate(capacity: 8, maximumWaiting: 1024)
    var controlHook: ControlHook?
    private let lock = NSLock()
    private var active: [SSHActiveForward] = []
    private var retries: [SSHPortForward: (id: UUID, task: Task<Void, Never>)] = [:]
    private var tails: [SSHPortForward: (id: UUID, done: Task<Void, Never>)] = [:]
    private var cancellers: [UUID: @Sendable () -> Void] = [:]
    private var requestCounts: [SSHPortForward: Int] = [:]
    private let maximumPerForward: Int
    private let maximumRequests: Int
    private var closed = false

    init(maximumPerForward: Int = 64, maximumRequests: Int = 1024) {
        self.maximumPerForward = maximumPerForward
        self.maximumRequests = maximumRequests
    }

    func requestCount(for forward: SSHPortForward) -> Int {
        lock.withLock { requestCounts[forward, default: 0] }
    }

    var isClosed: Bool { lock.withLock { closed } }
    var snapshot: [SSHActiveForward] { lock.withLock { active } }

    func isActive(_ forward: SSHPortForward) -> Bool {
        lock.withLock { active.contains { $0.forward == forward } }
    }

    func insert(_ forward: SSHActiveForward) throws {
        try lock.withLock {
            guard !closed else { throw SSHError.connectionLost }
            active.append(forward)
        }
    }

    func retryCancellation(
        of forward: SSHActiveForward, _ attempt: @escaping @Sendable (UUID) async -> Bool
    ) {
        lock.withLock {
            guard !closed else { return }
            var pending = forward
            pending.isPendingCancellation = true
            active.append(pending)
            let id = UUID()
            let task = Task.detached {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    if await attempt(id) { return }
                }
            }
            retries[forward.forward] = (id, task)
        }
    }

    func isPending(_ forward: SSHPortForward, id: UUID) -> Bool {
        lock.withLock { retries[forward]?.id == id }
    }

    func remove(_ forward: SSHPortForward) {
        let retry = lock.withLock {
            active.removeAll { $0.forward == forward }
            return retries.removeValue(forKey: forward)?.task
        }
        retry?.cancel()
    }

    /// Forgets every forward and cancels running requests. The master that
    /// held the listeners is stopping, so nothing is cancelled remotely.
    func close() {
        let (pending, retryTasks) = lock.withLock {
            closed = true
            active.removeAll()
            let retryTasks = retries.values.map(\.task)
            retries.removeAll()
            return (Array(cancellers.values), retryTasks)
        }
        for cancel in pending { cancel() }
        for task in retryTasks { task.cancel() }
    }

    /// Runs body after every earlier request for key has finished. With
    /// followsCancellation false, cancelling the caller does not interrupt
    /// body, so a started request always leaves the registry accurate.
    func ordered<Value: Sendable>(
        _ key: SSHPortForward, followsCancellation: Bool,
        _ body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let id = UUID()
        let task = try lock.withLock { () throws -> Task<Value, any Error> in
            guard !closed else { throw SSHError.connectionLost }
            let count = requestCounts[key, default: 0]
            guard count < maximumPerForward, cancellers.count < maximumRequests else {
                throw SSHError.execQueueFull
            }
            requestCounts[key] = count + 1
            let previous = tails[key]?.done
            let task = Task<Value, any Error> {
                await previous?.value
                try Task.checkCancellation()
                return try await body()
            }
            tails[key] = (id, Task { _ = await task.result })
            cancellers[id] = { task.cancel() }
            return task
        }
        defer {
            lock.withLock {
                cancellers[id] = nil
                let remaining = requestCounts[key, default: 1] - 1
                requestCounts[key] = remaining == 0 ? nil : remaining
                if tails[key]?.id == id { tails[key] = nil }
            }
        }
        guard followsCancellation else { return try await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Observes listeners on this Mac without sending data through them.
enum LocalListeners {
    /// One TCP listener of a process. `address` is 4 bytes for IPv4 and
    /// 16 for IPv6; `dualStack` marks an IPv6 socket that also takes IPv4.
    struct Listener {
        let family: Int32
        let address: [UInt8]
        let port: Int
        let dualStack: Bool

        var isWildcard: Bool { address.allSatisfy { $0 == 0 } }
    }

    /// The TCP listeners of process pid. Empty for a process of another
    /// user, whose descriptors are not visible without privileges.
    static func listeners(of pid: pid_t) -> [Listener] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        var result: [Listener] = []
        for descriptor in descriptors.prefix(Int(filled) / stride)
        where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                info.psi.soi_kind == SOCKINFO_TCP
            else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            let endpoint = tcp.tcpsi_ini
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: endpoint.insi_lport)))
            if endpoint.insi_vflag & UInt8(INI_IPV6) != 0 {
                let address = withUnsafeBytes(of: endpoint.insi_laddr.ina_6) { Array($0) }
                result.append(Listener(
                    family: AF_INET6, address: address, port: port,
                    dualStack: endpoint.insi_vflag & UInt8(INI_IPV4) != 0))
            } else if endpoint.insi_vflag & UInt8(INI_IPV4) != 0 {
                let address = withUnsafeBytes(of: endpoint.insi_laddr.ina_46.i46a_addr4) { Array($0) }
                result.append(Listener(family: AF_INET, address: address, port: port, dualStack: false))
            }
        }
        return result
    }

    /// True when process pid holds a TCP socket listening on exactly bind and port.
    static func owns(pid: pid_t, bind: SSHBindAddress, port: Int) -> Bool {
        guard let wanted = bind.bytes else { return false }
        return listeners(of: pid).contains {
            $0.port == port && $0.family == wanted.family && $0.address == wanted.address
        }
    }

    /// A process of this user whose listener conflicts with bind and port:
    /// the same address, or else a wildcard on either side within one
    /// family. BSD lets a wildcard and a specific listener share a port, so
    /// an exact match names the holder more reliably. Among processes that
    /// share one socket, such as a child between fork and exec, the oldest
    /// is the one that opened it.
    static func holder(of bind: SSHBindAddress, port: Int) -> SSHPortHolder? {
        guard let wanted = bind.bytes else { return nil }
        let wantedWildcard = wanted.address.allSatisfy { $0 == 0 }
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return nil }
        var exact: [ProcessIdentity] = []
        var wildcard: [ProcessIdentity] = []
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            for listener in listeners(of: pid) where listener.port == port {
                guard let identity = ProcessIdentity.lookup(pid) else { break }
                if listener.family == wanted.family && listener.address == wanted.address {
                    exact.append(identity)
                    break
                }
                let sameFamily = listener.family == wanted.family
                    || (listener.dualStack && wanted.family == AF_INET)
                if sameFamily, listener.isWildcard || wantedWildcard { wildcard.append(identity) }
            }
        }
        let oldest = (exact.isEmpty ? wildcard : exact).min {
            ($0.seconds, $0.micros) < ($1.seconds, $1.micros)
        }
        return oldest.map { SSHPortHolder(pid: $0.pid, processName: processName($0.pid)) }
    }

    private static func processName(_ pid: pid_t) -> String {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            let full = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return (full as NSString).lastPathComponent
        }
        var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return "" }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Repeats the bind the master attempted, with the same socket options,
    /// to name the reason it failed.
    static func bindFailure(_ bind: SSHBindAddress, port: Int) -> SSHForwardFailure {
        guard let (family, text) = bind.numeric else { return .invalidForward }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return .notListening }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if family == AF_INET6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        let result = withSocketAddress(family: family, text: text, port: port) { Darwin.bind(fd, $0, $1) }
        guard result != 0 else { return .notListening }
        switch errno {
        case EADDRINUSE: return .localPortInUse
        case EACCES, EPERM, EADDRNOTAVAIL: return .bindNotPermitted
        default: return .notListening
        }
    }

    /// Opens and closes one connection to the listener. Wildcard binds are
    /// reached through loopback of the same family.
    static func accepts(_ bind: SSHBindAddress, port: Int) async -> Bool {
        guard let (family, text) = bind.numeric else { return false }
        let target =
            switch text {
            case "0.0.0.0": "127.0.0.1"
            case "::": "::1"
            default: text
            }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { return false }
        let started = withSocketAddress(family: family, text: target, port: port) { Darwin.connect(fd, $0, $1) }
        if started != 0 {
            guard errno == EINPROGRESS else { return false }
            let waiter = DescriptorWaiter(.write)
            let timer = Task {
                try await Task.sleep(for: .seconds(2))
                waiter.finish(.failure(SSHError.forwardFailed(.notListening)))
            }
            defer { timer.cancel() }
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    waiter.start(fd: fd, continuation: continuation)
                }
            } catch {
                return false
            }
        }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 && failure == 0
    }

    private static func withSocketAddress(
        family: Int32, text: String, port: Int,
        _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            guard inet_pton(AF_INET, text, &address.sin_addr) == 1 else { return -1 }
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET6, text, &address.sin6_addr) == 1 else { return -1 }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    }
}

extension OpenSSHConnection {
    public func addForward(_ forward: SSHPortForward) async throws -> SSHActiveForward {
        let option = try forward.controlArguments()
        let deadline = ContinuousClock.now + .seconds(configuration.execTimeout)
        // The request rolls itself back when cancelled, so a result that is
        // ready when the caller is cancelled is still accurate.
        return try await admitted(checkingCancellationAfter: false) { [self] in
            try await forwards.ordered(forward, followsCancellation: true) { [self] in
                try await establish(forward, option: option, deadline: deadline)
            }
        }
    }

    public func cancelForward(_ forward: SSHPortForward) async throws {
        guard let option = try? forward.controlArguments() else { return }
        let deadline = ContinuousClock.now + .seconds(configuration.execTimeout)
        do {
            try await admitted(checkingCancellationAfter: false) { [self] in
                try await forwards.ordered(forward, followsCancellation: false) { [self] in
                    try await withdraw(forward, option: option, deadline: deadline)
                }
            }
        } catch {
            if forwards.isClosed || lock.withLock({ closing }) { return }
            throw error
        }
    }

    public func activeForwards() async -> [SSHActiveForward] {
        forwards.snapshot
    }

    private func establish(_ forward: SSHPortForward, option: [String], deadline: ContinuousClock.Instant)
        async throws -> SSHActiveForward
    {
        guard !forwards.isActive(forward) else { throw SSHError.forwardFailed(.alreadyActive) }
        try await acquireControl(until: deadline)
        defer { forwards.gate.release() }
        try Task.checkCancellation()
        guard !transportLost() else {
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        var active = SSHActiveForward(forward: forward, port: forward.port)
        let result: CompletedProcess
        do {
            result = try await runControl(["-O", "forward"] + option, deadline: deadline)
        } catch {
            await rollBack(active, option: option)
            throw error
        }
        guard result.exitCode == 0 else {
            if transportLost() {
                noteDeadMaster()
                throw SSHError.connectionLost
            }
            if forward.isRemote { throw SSHError.forwardFailed(.refusedByServer) }
            let reason = LocalListeners.bindFailure(forward.bind, port: forward.port)
            if reason == .localPortInUse {
                throw SSHError.localPortInUse(
                    port: forward.port, holder: LocalListeners.holder(of: forward.bind, port: forward.port))
            }
            throw SSHError.forwardFailed(reason)
        }
        do {
            if forward.isRemote {
                if active.port == 0 {
                    // OpenSSH prints the allocated port alone on stdout.
                    let text = String(decoding: result.stdout, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let allocated = Int(text), (1...65535).contains(allocated) else {
                        throw SSHError.forwardFailed(.notListening)
                    }
                    active.port = allocated
                }
            } else {
                guard let pid = master?.pid, LocalListeners.owns(pid: pid, bind: forward.bind, port: active.port)
                else { throw SSHError.forwardFailed(.notListening) }
                if case .dynamic = forward {
                    guard await LocalListeners.accepts(forward.bind, port: active.port) else {
                        throw SSHError.forwardFailed(.notListening)
                    }
                }
            }
            try Task.checkCancellation()
            try forwards.insert(active)
            return active
        } catch {
            await rollBack(active, option: option)
            throw error
        }
    }

    /// Cancels a forward the master may hold although the request failed,
    /// timed out or was cancelled. Runs outside the caller's cancellation.
    private func rollBack(_ active: SSHActiveForward, option: [String]) async {
        guard !forwards.isClosed else { return }
        let forward = active.forward
        await Task.detached { [self] in
            do {
                try await confirmCancellation(
                    forward, option: option, deadline: .now + .seconds(5))
            } catch {
                forwards.retryCancellation(of: active) { [weak self] id in
                    guard let self else { return true }
                    return await retryCancellation(forward, option: option, id: id)
                }
            }
        }.value
    }

    private func retryCancellation(_ forward: SSHPortForward, option: [String], id: UUID) async -> Bool {
        do {
            return try await admitted(checkingCancellationAfter: false) { [self] in
                try await forwards.ordered(forward, followsCancellation: true) { [self] in
                    guard forwards.isPending(forward, id: id) else { return true }
                    try await withdraw(forward, option: option, deadline: .now + .seconds(5))
                    return true
                }
            }
        } catch {
            return forwards.isClosed || !forwards.isPending(forward, id: id)
        }
    }

    private func withdraw(_ forward: SSHPortForward, option: [String], deadline: ContinuousClock.Instant)
        async throws
    {
        guard forwards.isActive(forward) else { return }
        try await acquireControl(until: deadline)
        defer { forwards.gate.release() }
        try await confirmCancellation(forward, option: option, deadline: deadline)
        forwards.remove(forward)
    }

    private func confirmCancellation(_ forward: SSHPortForward, option: [String], deadline: ContinuousClock.Instant)
        async throws
    {
        guard !transportLost() else {
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        let result = try await runControl(["-O", "cancel"] + option, deadline: deadline)
        if transportLost() {
            noteDeadMaster()
            throw SSHError.connectionLost
        }
        // OpenSSH 10.5 exits 0 when the master rejects a cancel, so the
        // reply text and the listener decide. "port not forwarded" means
        // the master no longer holds it.
        let text = String(decoding: result.stderr, as: UTF8.self)
        let absent = text.contains("port not forwarded")
            || (!forward.isRemote && text.contains("port not found"))
        let acknowledged = result.exitCode == 0 && !text.contains("forwarding request failed")
        guard acknowledged || absent else { throw SSHError.unknown(text: "Forward cancel failed") }
        if !forward.isRemote, let pid = master?.pid,
            LocalListeners.owns(pid: pid, bind: forward.bind, port: forward.port)
        {
            throw SSHError.unknown(text: "Forward still listening")
        }
    }

    private func acquireControl(until deadline: ContinuousClock.Instant) async throws {
        do {
            try await forwards.gate.acquire(until: deadline)
        } catch AsyncGate.AdmissionError.full {
            throw SSHError.execQueueFull
        } catch AsyncGate.AdmissionError.deadline {
            throw SSHError.timedOut(endpoint: endpoint)
        }
    }

    private func runControl(_ arguments: [String], deadline: ContinuousClock.Instant) async throws
        -> CompletedProcess
    {
        if let hook = forwards.controlHook {
            return try await hook(arguments) { [self] in
                try await launchControl(arguments, deadline: deadline)
            }
        }
        return try await launchControl(arguments, deadline: deadline)
    }

    private func launchControl(_ arguments: [String], deadline: ContinuousClock.Instant) async throws
        -> CompletedProcess
    {
        guard let lease = currentLease else { throw SSHError.connectionLost }
        let seconds = remainingSeconds(until: deadline)
        guard seconds > 0 else { throw SSHError.timedOut(endpoint: endpoint) }
        let argv = SSHCommandBuilder.controlArguments(
            sshPath: configuration.sshPath, configFile: SSHConnectionPaths.slaveConfigName,
            controlSocket: SSHConnectionPaths.controlSocketName, alias: "target", request: arguments)
        do {
            return try await ProcessRunner.run(
                path: configuration.sshPath, arguments: argv, environment: baseEnvironment,
                timeout: seconds, outputLimit: 65536,
                supervision: ChildSupervision(helper: configuration.askpassPath, lease: lease))
        } catch let error as SSHError {
            if case .unknown(let text) = error, text.contains("timed out") {
                throw SSHError.timedOut(endpoint: endpoint)
            }
            throw error
        }
    }
}
