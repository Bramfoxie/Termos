import Foundation

/// Forwards of one connection. Requests for the same forward run one after
/// another in call order; requests for different forwards run concurrently
/// up to the gate's capacity.
final class ForwardRegistry: @unchecked Sendable {
    let gate = AsyncGate(capacity: 8, maximumWaiting: 1024)
    private let lock = NSLock()
    private var active: [SSHActiveForward] = []
    private var tails: [SSHPortForward: (id: UUID, done: Task<Void, Never>)] = [:]
    private var cancellers: [UUID: @Sendable () -> Void] = [:]
    private var closed = false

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

    func remove(_ forward: SSHPortForward) {
        lock.withLock { active.removeAll { $0.forward == forward } }
    }

    /// Forgets every forward and cancels running requests. The master that
    /// held the listeners is stopping, so nothing is cancelled remotely.
    func close() {
        let pending = lock.withLock {
            closed = true
            active.removeAll()
            return Array(cancellers.values)
        }
        for cancel in pending { cancel() }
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
    /// True when process pid holds a TCP socket listening on exactly bind and port.
    static func owns(pid: pid_t, bind: SSHBindAddress, port: Int) -> Bool {
        guard let (family, text) = bind.numeric else { return false }
        var wanted = in6_addr()
        guard inet_pton(family, text, &wanted) == 1 else { return false }
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let filled = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return false }
        for descriptor in descriptors.prefix(Int(filled) / stride)
        where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                info.psi.soi_kind == SOCKINFO_TCP
            else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            let endpoint = tcp.tcpsi_ini
            guard tcp.tcpsi_state == TSI_S_LISTEN,
                Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: endpoint.insi_lport))) == port
            else { continue }
            if family == AF_INET {
                guard endpoint.insi_vflag & UInt8(INI_IPV4) != 0 else { continue }
                var address = endpoint.insi_laddr.ina_46.i46a_addr4
                if memcmp(&address, &wanted, MemoryLayout<in_addr>.size) == 0 { return true }
            } else {
                guard endpoint.insi_vflag & UInt8(INI_IPV6) != 0 else { continue }
                var address = endpoint.insi_laddr.ina_6
                if memcmp(&address, &wanted, MemoryLayout<in6_addr>.size) == 0 { return true }
            }
        }
        return false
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
        do {
            let result = try await runControl(["-O", "forward"] + option, deadline: deadline)
            guard result.exitCode == 0 else {
                if transportLost() {
                    noteDeadMaster()
                    throw SSHError.connectionLost
                }
                if forward.isRemote { throw SSHError.forwardFailed(.refusedByServer) }
                throw SSHError.forwardFailed(LocalListeners.bindFailure(forward.bind, port: forward.port))
            }
            var port = forward.port
            if forward.isRemote {
                if port == 0 {
                    // OpenSSH prints the allocated port alone on stdout.
                    let text = String(decoding: result.stdout, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let allocated = Int(text), (1...65535).contains(allocated) else {
                        throw SSHError.forwardFailed(.notListening)
                    }
                    port = allocated
                }
            } else {
                guard let pid = master?.pid, LocalListeners.owns(pid: pid, bind: forward.bind, port: port)
                else { throw SSHError.forwardFailed(.notListening) }
                if case .dynamic = forward {
                    guard await LocalListeners.accepts(forward.bind, port: port) else {
                        throw SSHError.forwardFailed(.notListening)
                    }
                }
            }
            try Task.checkCancellation()
            let active = SSHActiveForward(forward: forward, port: port)
            try forwards.insert(active)
            return active
        } catch {
            await rollBack(option)
            throw error
        }
    }

    /// Cancels a forward the master may hold although the request failed,
    /// timed out or was cancelled. Runs outside the caller's cancellation.
    private func rollBack(_ option: [String]) async {
        guard !forwards.isClosed, !transportLost() else { return }
        let deadline = ContinuousClock.now + .seconds(5)
        await Task.detached { [self] in
            _ = try? await runControl(["-O", "cancel"] + option, deadline: deadline)
        }.value
    }

    private func withdraw(_ forward: SSHPortForward, option: [String], deadline: ContinuousClock.Instant)
        async throws
    {
        guard forwards.isActive(forward) else { return }
        try await acquireControl(until: deadline)
        defer { forwards.gate.release() }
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
        let rejected =
            result.exitCode != 0
            || (text.contains("forwarding request failed") && !text.contains("port not forwarded"))
        if !forward.isRemote, let pid = master?.pid,
            LocalListeners.owns(pid: pid, bind: forward.bind, port: forward.port)
        {
            throw SSHError.unknown(text: "Forward still listening")
        }
        if rejected && forward.isRemote { throw SSHError.unknown(text: "Forward cancel failed") }
        forwards.remove(forward)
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
        guard let lease else { throw SSHError.connectionLost }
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
