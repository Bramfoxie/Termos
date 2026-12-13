import Foundation
import TermosTerminal

/// The byte source of a watch tab: what agent commands print, for a terminal that takes no
/// input. Typed keys are dropped. `push` waits while more than `capacity` bytes wait for the
/// terminal, so a slow terminal slows the command instead of growing memory.
final class AIWatchFeed: TerminalIO, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var buffered = 0
    private var reader: CheckedContinuation<Data?, any Error>?
    private var writers: [CheckedContinuation<Void, Never>] = []
    private var closed = false
    private let capacity: Int

    init(capacity: Int = 2 << 20) {
        self.capacity = capacity
    }

    /// Queues output for display. Bare line feeds become CR LF, since output of a command
    /// without a terminal does not carry them.
    func push(_ data: Data) async {
        guard !data.isEmpty else { return }
        let text = Self.terminalLines(data)
        var offset = text.startIndex
        while offset < text.endIndex {
            let end = text.index(offset, offsetBy: min(terminalChunkLimit, text.endIndex - offset))
            await waitForRoom()
            deliver(Data(text[offset..<end]))
            offset = end
        }
    }

    func read() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if reader != nil {
                lock.unlock()
                continuation.resume(throwing: TerminalIOError.concurrentRead)
                return
            }
            if !chunks.isEmpty {
                let chunk = chunks.removeFirst()
                buffered -= chunk.count
                let woken = takeWriters()
                lock.unlock()
                woken.forEach { $0.resume() }
                continuation.resume(returning: chunk)
                return
            }
            if closed {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            reader = continuation
            lock.unlock()
        }
    }

    func write(_ data: Data) async throws {}

    func resize(cols: Int, rows: Int) {}

    func close() {
        lock.lock()
        closed = true
        let waiting = reader
        reader = nil
        chunks.removeAll()
        buffered = 0
        let woken = writers
        writers.removeAll()
        lock.unlock()
        waiting?.resume(returning: nil)
        woken.forEach { $0.resume() }
    }

    private func waitForRoom() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if closed || buffered < capacity {
                lock.unlock()
                continuation.resume()
                return
            }
            writers.append(continuation)
            lock.unlock()
        }
    }

    private func deliver(_ chunk: Data) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        if let waiting = reader {
            reader = nil
            lock.unlock()
            waiting.resume(returning: chunk)
            return
        }
        chunks.append(chunk)
        buffered += chunk.count
        lock.unlock()
    }

    private func takeWriters() -> [CheckedContinuation<Void, Never>] {
        guard buffered < capacity else { return [] }
        defer { writers.removeAll() }
        return writers
    }

    static func terminalLines(_ data: Data) -> Data {
        var result = Data()
        result.reserveCapacity(data.count + data.count / 16)
        var previous: UInt8 = 0
        for byte in data {
            if byte == 0x0A, previous != 0x0D { result.append(0x0D) }
            result.append(byte)
            previous = byte
        }
        return result
    }
}
