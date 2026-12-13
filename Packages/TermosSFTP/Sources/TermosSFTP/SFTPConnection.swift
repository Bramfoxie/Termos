import Foundation

/// Transport state shared by the client and its three background tasks. The
/// tasks hold the connection, never the client, so a client that is dropped
/// can shut the connection down.
final class SFTPConnection: @unchecked Sendable {
    let channel: SFTPChannel
    let pending: PendingTable
    let limiter: AsyncSemaphore
    let stallTimeout: Duration?

    private let lock = NSLock()
    private var lastActivity = ContinuousClock.now
    private var handshaking = false
    private var tasks: [Task<Void, Never>] = []
    private var shutDown = false
    private var closing: Task<Void, Never>?

    init(
        channel: SFTPChannel,
        pending: PendingTable = PendingTable(),
        maximumOutstandingRequests: Int,
        stallTimeout: Duration?
    ) {
        self.channel = channel
        self.pending = pending
        self.limiter = AsyncSemaphore(value: maximumOutstandingRequests)
        self.stallTimeout = stallTimeout
    }

    /// Queues a packet. Packets leave in queue order, one channel write at a
    /// time. False once the connection has ended.
    func send(_ packet: Data, id: UInt32) -> Bool {
        pending.enqueue(id: id, packet: packet)
    }

    /// Notes server traffic. Only the handshake relies on it: after that each
    /// request and each channel write has its own deadline.
    func touch() {
        lock.withLock { lastActivity = ContinuousClock.now }
    }

    func setHandshaking(_ value: Bool) {
        lock.withLock {
            handshaking = value
            lastActivity = ContinuousClock.now
        }
    }

    func startWatchdog() {
        guard let stallTimeout else {
            return
        }
        let interval = min(stallTimeout / 4, .seconds(1))
        spawn { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: max(interval, .milliseconds(5)))
                let state = lock.withLock { (handshaking, lastActivity) }
                let now = ContinuousClock.now
                let stalled = state.0
                    ? now - state.1 > stallTimeout
                    : pending.isStalled(longerThan: stallTimeout, now: now)
                if stalled {
                    await fail(.timedOut)
                    return
                }
            }
        }
    }

    func startWriter() {
        spawn { [self] in
            while let next = await pending.nextToWrite() {
                do {
                    try await channel.write(next.packet)
                } catch {
                    await fail(.connectionLost)
                    return
                }
                pending.writeFinished(id: next.id)
            }
        }
    }

    func startPump() {
        spawn { [self] in
            var parser = SFTPPacketParser()
            while !Task.isCancelled {
                do {
                    guard let chunk = try await channel.read() else {
                        await fail(.connectionLost)
                        return
                    }
                    parser.append(chunk)
                    while let packet = try parser.nextPacket() {
                        pending.deliver(type: packet.type, payload: packet.payload)
                    }
                } catch let error as SFTPError {
                    await fail(error)
                    return
                } catch {
                    if !Task.isCancelled {
                        await fail(.connectionLost)
                    }
                    return
                }
            }
        }
    }

    /// Ends the connection once: every pending and later request gets the
    /// first error recorded, queued packets are dropped and the channel is
    /// closed. Every caller returns after the channel close has finished.
    func fail(_ error: SFTPError) async {
        let effective = pending.setTerminalIfUnset(error)
        pending.failAll(effective)
        let (closing, running): (Task<Void, Never>, [Task<Void, Never>]) = lock.withLock {
            if let closing {
                return (closing, [])
            }
            let created = Task.detached { [channel] in
                await channel.close()
            }
            self.closing = created
            shutDown = true
            let running = tasks
            tasks = []
            return (created, running)
        }
        for task in running {
            task.cancel()
        }
        await closing.value
    }

    var runningTaskCount: Int {
        lock.withLock { tasks.count }
    }

    /// For a client that is dropped without close: ends the connection in
    /// the background.
    func abandon() {
        Task.detached { [self] in
            await fail(.closed)
        }
    }

    private func spawn(_ body: @escaping @Sendable () async -> Void) {
        let task = Task.detached(operation: body)
        let late = lock.withLock {
            if shutDown {
                return true
            }
            tasks.append(task)
            return false
        }
        if late {
            task.cancel()
        }
    }
}
