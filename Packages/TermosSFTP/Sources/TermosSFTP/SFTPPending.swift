import Foundation

final class PendingTable: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt32 = 1
    private var slots: [UInt32: ExchangeSlot] = [:]
    private var terminal: SFTPError?

    func claim() throws -> (id: UInt32, slot: ExchangeSlot) {
        lock.lock()
        defer { lock.unlock() }
        if let terminal {
            throw terminal
        }
        let id = nextID
        nextID &+= 1
        if nextID == 0 {
            nextID = 1
        }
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

    func setTerminalIfUnset(_ error: SFTPError) {
        lock.lock()
        if terminal == nil {
            terminal = error
        }
        lock.unlock()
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

    func wait(id: UInt32, table: PendingTable, skipCancellationCheck: Bool) async throws
        -> SFTPResponse
    {
        if !skipCancellationCheck {
            do {
                try Task.checkCancellation()
            } catch {
                table.abandon(id: id)
                throw error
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
