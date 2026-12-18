import Foundation
import Synchronization
import Testing
@testable import TermosTerminal

private final class FedSink: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var batches: [Data] = []

    func feed(_ batch: Data) {
        lock.withLock { batches.append(batch) }
    }

    var total: Int {
        lock.withLock { batches.reduce(0) { $0 + $1.count } }
    }
}

@Suite("Feed pump")
struct FeedPumpTests {
    @Test("A flood past the bound never overfills the queue")
    func floodStaysBounded() async {
        let chunk = Data(repeating: 0x41, count: 64 * 1024)
        let chunkCount = 1024
        let cap = 256 * 1024
        let sink = FedSink()
        let pump = FeedPump(
            coalescer: FeedCoalescer(maxBatchBytes: 64 * 1024, queueCapBytes: cap),
            sink: { sink.feed($0) })
        for _ in 0..<chunkCount {
            if await pump.pauseRequested {
                await pump.flushTick()
                await pump.flushTick()
            }
            try? await pump.waitForRoom()
            await pump.append(chunk)
        }
        await pump.drainRemaining()
        #expect(sink.total == chunk.count * chunkCount)
        #expect(await pump.highWater == cap)
    }

    @Test("Abort wakes a parked reader")
    func abortWakesReader() async throws {
        let pump = FeedPump(coalescer: FeedCoalescer(maxBatchBytes: 64, queueCapBytes: 128), sink: { _ in })
        await pump.append(Data(repeating: 0x41, count: 128))
        let waiter = Task { try await pump.waitForRoom() }
        try await until { await pump.waiting }
        await pump.abort()
        await pump.append(Data([1]))
        await pump.drainRemaining()
        #expect(await pump.bufferedBytes == 0)
        await #expect(throws: CancellationError.self) { try await pump.waitForRoom() }
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
        #expect(await pump.isFinished)
    }

    @Test("Ticks after finish feed nothing")
    func lateTicksIgnored() async {
        let sink = FedSink()
        let pump = FeedPump(sink: { sink.feed($0) })
        await pump.append(Data(repeating: 0x41, count: 100))
        await pump.flushTick()
        #expect(sink.total == 100)
        await pump.append(Data(repeating: 0x42, count: 50))
        await pump.finish()
        await pump.flushTick()
        #expect(sink.total == 100)
        #expect(await pump.isFinished)
    }

    @Test("Drain feeds everything left in the queue")
    func drainFeedsAll() async {
        let sink = FedSink()
        let pump = FeedPump(coalescer: FeedCoalescer(maxBatchBytes: 64, queueCapBytes: 1024), sink: { sink.feed($0) })
        var expected = Data()
        for i in 0..<10 {
            let chunk = Data(repeating: UInt8(i), count: 100)
            expected.append(chunk)
            await pump.append(chunk)
        }
        await pump.drainRemaining()
        #expect(Data(sink.batches.joined()) == expected)
        #expect(await pump.bufferedBytes == 0)
    }

    @Test("Cancelling wakes a parked reader")
    func cancelWakesReader() async throws {
        let pump = FeedPump(coalescer: FeedCoalescer(maxBatchBytes: 64, queueCapBytes: 128), sink: { _ in })
        await pump.append(Data(repeating: 0x41, count: 128))
        let waiter = Task { try await pump.waitForRoom() }
        try await until { await pump.waiting }
        waiter.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
    }

    @Test func fullQueueResumesAtHalf() async throws {
        let ticks = Mutex(UInt64(0))
        let pump = FeedPump(
            coalescer: FeedCoalescer(maxBatchBytes: 256 * 1024),
            now: {
                ticks.withLock { elapsed in
                    elapsed += 4_000_000
                    return elapsed
                }
            }, sink: { _ in })
        let chunk = Data(count: terminalChunkLimit)
        for _ in 0..<16 { await pump.append(chunk) }
        let waiter = Task { try await pump.waitForRoom() }
        defer { waiter.cancel() }
        try await until { await pump.waiting }
        await pump.flushTick()
        #expect(await pump.waiting)
        await pump.flushTick()
        #expect(await !pump.waiting)
        try await waiter.value
        #expect(await pump.highWater == 1 << 20)
    }

    @Test func frameBudgetStopsBetweenSlices() async {
        let time = Mutex(UInt64(0))
        let sink = FedSink()
        let pump = FeedPump(
            coalescer: FeedCoalescer(maxBatchBytes: 4), now: { time.withLock { $0 } },
            sink: { bytes in
                sink.feed(bytes)
                time.withLock { $0 += 1_500_000 }
            })
        let input = Data(0..<20)
        await pump.append(input)
        await pump.flushTick()
        #expect(sink.total == 12)
        #expect(await pump.bufferedBytes == 8)
        await pump.flushTick()
        #expect(Data(sink.batches.joined()) == input)
    }

    @Test func singleTickInFlight() async throws {
        let release = DispatchSemaphore(value: 0)
        let entered = LockedBox(false)
        let sink = FedSink()
        let aborted = LockedBox(false)
        let pump = FeedPump(sink: { batch in
            entered.set(true)
            release.wait()
            if !aborted.get() { sink.feed(batch) }
        })
        await pump.append(Data([1]))
        #expect(pump.scheduleTick())
        defer { release.signal() }
        try await until { entered.get() }
        for _ in 0..<100 { #expect(!pump.scheduleTick()) }
        pump.cancel()
        aborted.set(true)
        release.signal()
        try await until { await pump.isFinished }
        #expect(sink.total == 0)
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func set(_ value: Value) {
        lock.withLock { self.value = value }
    }

    func get() -> Value {
        lock.withLock { value }
    }
}
