import Foundation

/// Requests that were claimed but whose reply is outstanding, and the queue
/// of their packets that the single writer drains. One lock covers both, so
/// a cancelled request is either removed from the queue before it starts or
/// is known to have started. Every slot holds one permit of the connection's
/// limiter until it leaves the table, or until its bytes have left the
/// queue for a request whose caller gave up.
final class PendingTable: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt32
    private var slots: [UInt32: ExchangeSlot] = [:]
    private var queue: [UInt32] = []
    private var writing: UInt32?
    private var writeStartedAt: ContinuousClock.Instant?
    private var writer: CheckedContinuation<(id: UInt32, packet: Data)?, Never>?
    private var terminal: SFTPError?
    private var running = false

    init(firstID: UInt32 = 1) {
        nextID = firstID == 0 ? 1 : firstID
    }

    func rewind(to id: UInt32) {
        lock.withLock { nextID = id }
    }

    var count: Int {
        lock.withLock { slots.count }
    }

    var queuedCount: Int {
        lock.withLock { queue.count }
    }

    var terminalError: SFTPError? {
        lock.withLock { terminal }
    }

    func markRunning() {
        lock.withLock { running = true }
    }

    /// Takes a slot for a request. The release closure runs once when the
    /// slot is finished, wherever that happens.
    func claim(
        mutating: Bool = false,
        onLateReply: (@Sendable (SFTPResponse) -> Void)? = nil,
        release: (@Sendable () -> Void)? = nil
    ) throws -> (id: UInt32, slot: ExchangeSlot) {
        lock.lock()
        defer { lock.unlock() }
        if let terminal {
            throw terminal
        }
        guard running else {
            throw SFTPError.notStarted
        }
        // After a wrap an id can still belong to a request that never got
        // its reply, so skip ids in use.
        while nextID == 0 || slots[nextID] != nil {
            nextID &+= 1
        }
        let id = nextID
        nextID &+= 1
        let slot = ExchangeSlot(mutating: mutating, onLateReply: onLateReply, release: release)
        slots[id] = slot
        return (id, slot)
    }

    /// Drops a slot whose packet never reached the queue.
    func abandon(id: UInt32) {
        lock.lock()
        let slot = slots.removeValue(forKey: id)
        queue.removeAll { $0 == id }
        lock.unlock()
        slot?.finish()
    }

    /// Queues the packet for the writer. False once the table has failed.
    func enqueue(id: UInt32, packet: Data) -> Bool {
        lock.lock()
        guard terminal == nil, let slot = slots[id] else {
            lock.unlock()
            return false
        }
        slot.packet = packet
        queue.append(id)
        if let waiting = writer, let next = takeNextLocked() {
            writer = nil
            lock.unlock()
            waiting.resume(returning: next)
        } else {
            lock.unlock()
        }
        return true
    }

    private func takeNextLocked() -> (id: UInt32, packet: Data)? {
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard let slot = slots[id], slot.phase == .queued, let packet = slot.packet else {
                continue
            }
            slot.packet = nil
            slot.phase = .writing
            writing = id
            writeStartedAt = ContinuousClock.now
            return (id, packet)
        }
        return nil
    }

    /// The next packet to write, or nil once the table has failed.
    func nextToWrite() async -> (id: UInt32, packet: Data)? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if terminal != nil {
                lock.unlock()
                continuation.resume(returning: nil)
            } else if let next = takeNextLocked() {
                lock.unlock()
                continuation.resume(returning: next)
            } else {
                writer = continuation
                lock.unlock()
            }
        }
    }

    func writeFinished(id: UInt32) {
        lock.lock()
        writing = nil
        writeStartedAt = nil
        guard let slot = slots[id] else {
            lock.unlock()
            return
        }
        slot.phase = .sent
        slot.sentAt = ContinuousClock.now
        var finished: ExchangeSlot?
        if slot.isAbandoned, !slot.keepsLateReply {
            slots.removeValue(forKey: id)
            finished = slot
        }
        lock.unlock()
        finished?.finish()
    }

    /// True when the packet being written, or a request that was sent, has
    /// waited longer than the limit.
    func isStalled(longerThan limit: Duration, now: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock {
            if let started = writeStartedAt, now - started > limit {
                return true
            }
            return slots.values.contains { slot in
                slot.phase == .sent && slot.sentAt.map { now - $0 > limit } == true
            }
        }
    }

    /// The caller gave up. A request that never started is withdrawn. One
    /// that started stays in the table until its bytes are out, and a
    /// request that creates a handle until its reply has been closed.
    /// A mutating request that may have reached the server tells its caller
    /// so.
    func cancel(id: UInt32) {
        lock.lock()
        guard let slot = slots[id] else {
            lock.unlock()
            return
        }
        var error: Error = CancellationError()
        var finished: ExchangeSlot?
        switch slot.phase {
        case .queued:
            queue.removeAll { $0 == id }
            slots.removeValue(forKey: id)
            finished = slot
        case .writing:
            slot.isAbandoned = true
            if slot.mutating {
                error = SFTPError.cancelledAfterSend
            }
        case .sent:
            if slot.mutating {
                error = SFTPError.cancelledAfterSend
            }
            if slot.keepsLateReply {
                slot.isAbandoned = true
            } else {
                slots.removeValue(forKey: id)
                finished = slot
            }
        }
        lock.unlock()
        slot.complete(.failure(error))
        finished?.finish()
    }

    func deliver(type: UInt8, payload: Data) {
        guard payload.count >= 4 else {
            return
        }
        let base = payload.startIndex
        let id = (UInt32(payload[base]) << 24)
            | (UInt32(payload[base + 1]) << 16)
            | (UInt32(payload[base + 2]) << 8)
            | UInt32(payload[base + 3])
        lock.lock()
        let slot = slots.removeValue(forKey: id)
        lock.unlock()
        guard let slot else {
            return
        }
        slot.finish()
        slot.complete(
            Result { try SFTPProtocol.decodeResponse(type: type, payload: payload) }
        )
    }

    func failAll(_ error: SFTPError) {
        lock.lock()
        let taken = slots
        slots.removeAll()
        queue.removeAll()
        let waiting = writer
        writer = nil
        lock.unlock()
        waiting?.resume(returning: nil)
        for slot in taken.values {
            slot.finish()
            slot.complete(.failure(error))
        }
    }

    /// Records the first terminal error and returns the one in force.
    @discardableResult
    func setTerminalIfUnset(_ error: SFTPError) -> SFTPError {
        lock.lock()
        defer { lock.unlock() }
        if terminal == nil {
            terminal = error
        }
        return terminal ?? error
    }
}

final class ExchangeSlot: @unchecked Sendable {
    enum Phase {
        case queued
        case writing
        case sent
    }

    // Phase, packet, sentAt and isAbandoned belong to the table's lock.
    var phase = Phase.queued
    var packet: Data?
    var sentAt: ContinuousClock.Instant?
    var isAbandoned = false
    let mutating: Bool

    private let lock = NSLock()
    private var waiter: CheckedContinuation<SFTPResponse, Error>?
    private var result: Result<SFTPResponse, Error>?
    private var onLateReply: (@Sendable (SFTPResponse) -> Void)?
    private var release: (@Sendable () -> Void)?

    init(
        mutating: Bool = false,
        onLateReply: (@Sendable (SFTPResponse) -> Void)? = nil,
        release: (@Sendable () -> Void)? = nil
    ) {
        self.mutating = mutating
        self.onLateReply = onLateReply
        self.release = release
    }

    var keepsLateReply: Bool {
        lock.withLock { onLateReply != nil }
    }

    /// Returns the permit. Safe to call more than once.
    func finish() {
        let taken: (@Sendable () -> Void)? = lock.withLock {
            let taken = release
            release = nil
            return taken
        }
        taken?()
    }

    func setWaiter(_ continuation: CheckedContinuation<SFTPResponse, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            waiter = continuation
            lock.unlock()
        }
    }

    func complete(_ newResult: Result<SFTPResponse, Error>) {
        lock.lock()
        guard result == nil else {
            // The caller left before the reply came.
            let late = onLateReply
            onLateReply = nil
            lock.unlock()
            if let late, case .success(let response) = newResult {
                late(response)
            }
            return
        }
        result = newResult
        if case .failure(let error) = newResult, error is CancellationError {
            // Keep the handler for the reply that is still on its way.
        } else {
            onLateReply = nil
        }
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(with: newResult)
    }

    /// With cancellable false the wait ends only with a reply or a failure
    /// of the connection.
    func wait(id: UInt32, table: PendingTable, cancellable: Bool = true) async throws
        -> SFTPResponse
    {
        guard cancellable else {
            return try await withCheckedThrowingContinuation { continuation in
                self.setWaiter(continuation)
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.setWaiter(continuation)
            }
        } onCancel: {
            table.cancel(id: id)
        }
    }
}
