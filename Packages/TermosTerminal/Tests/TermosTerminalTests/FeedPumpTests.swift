import Foundation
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
        let producer = Task {
            for _ in 0..<chunkCount {
                try? await pump.waitForRoom()
                await pump.append(chunk)
            }
        }
        var maxBuffered = 0
        var ticks = 0
        let totalExpected = chunk.count * chunkCount
        while sink.total < totalExpected, ticks < chunkCount * 4 {
            await pump.flushTick()
            ticks += 1
            maxBuffered = max(maxBuffered, await pump.bufferedBytes)
            if ticks % 16 == 0 { await Task.yield() }
        }
        await producer.value
        var drainTicks = 0
        while await pump.bufferedBytes > 0, drainTicks < chunkCount * 2 {
            await pump.flushTick()
            drainTicks += 1
        }
        #expect(sink.total == totalExpected)
        #expect(maxBuffered <= cap + chunk.count)
    }

    @Test("Abort wakes a parked reader")
    func abortWakesReader() async {
        let pump = FeedPump(coalescer: FeedCoalescer(maxBatchBytes: 64, queueCapBytes: 128), sink: { _ in })
        await pump.append(Data(repeating: 0x41, count: 128))
        let waiter = Task { try await pump.waitForRoom() }
        await Task.yield()
        await pump.abort()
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
    func cancelWakesReader() async {
        let pump = FeedPump(coalescer: FeedCoalescer(maxBatchBytes: 64, queueCapBytes: 128), sink: { _ in })
        await pump.append(Data(repeating: 0x41, count: 128))
        let waiter = Task { try await pump.waitForRoom() }
        await Task.yield()
        waiter.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
    }

    @Test("A claimed tick makes the next tick skip")
    func singleTickInFlight() async {
        let pump = FeedPump(sink: { _ in })
        #expect(await pump.claimTick())
        #expect(!(await pump.claimTick()))
        await pump.endTick()
        #expect(await pump.claimTick())
        await pump.endTick()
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
