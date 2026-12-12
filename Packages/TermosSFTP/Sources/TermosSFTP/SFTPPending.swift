import Foundation

final class PendingTable: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt32
    private var slots: [UInt32: ExchangeSlot] = [:]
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

    var terminalError: SFTPError? {
        lock.withLock { terminal }
    }

    func markRunning() {
        lock.withLock { running = true }
    }

    func claim() throws -> (id: UInt32, slot: ExchangeSlot) {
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
        let slot = ExchangeSlot()
        slots[id] = slot
        return (id, slot)
    }

    func abandon(id: UInt32) {
        lock.lock()
        slots.removeValue(forKey: id)
        lock.unlock()
    }

    func cancel(id: UInt32) {
        lock.lock()
        let slot = slots.removeValue(forKey: id)
        lock.unlock()
        slot?.complete(.failure(CancellationError()))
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
        slot.complete(
            Result { try SFTPProtocol.decodeResponse(type: type, payload: payload) }
        )
    }

    func failAll(_ error: SFTPError) {
        lock.lock()
        let taken = slots
        slots.removeAll()
        lock.unlock()
        for slot in taken.values {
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
    private let lock = NSLock()
    private var waiter: CheckedContinuation<SFTPResponse, Error>?
    private var result: Result<SFTPResponse, Error>?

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
            lock.unlock()
            return
        }
        result = newResult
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
        do {
            try Task.checkCancellation()
        } catch {
            table.abandon(id: id)
            throw error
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
