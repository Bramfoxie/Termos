import Foundation
import Testing
import Synchronization
@testable import TermosTerminal

private struct DeterministicBytes {
    var state: UInt64 = 0x1234_5678_9ABC_DEF1

    mutating func nextChunk(maxLength: Int) -> Data {
        var length = 1 + Int(next() % UInt64(max(maxLength, 1)))
        var bytes = [UInt8]()
        bytes.reserveCapacity(length)
        while length > 0 {
            let value = next()
            for shift in stride(from: 0, to: 64, by: 8) {
                if length == 0 { break }
                bytes.append(UInt8((value >> shift) & 0xFF))
                length -= 1
            }
        }
        return Data(bytes)
    }

    private mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

@Suite("Feed coalescer")
struct FeedCoalescerTests {
    @Test func consumedStorageIsReleased() {
        let released = Mutex(false)
        var feed = FeedCoalescer(maxBatchBytes: terminalChunkLimit)
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: terminalChunkLimit, alignment: 1)
        bytes.initializeMemory(as: UInt8.self, repeating: 65, count: terminalChunkLimit)
        feed.append(Data(bytesNoCopy: bytes, count: terminalChunkLimit, deallocator: .custom { pointer, _ in
            pointer.deallocate()
            released.withLock { $0 = true }
        }))
        feed.append(Data([66]))
        _ = feed.flush()
        #expect(released.withLock { $0 })
        #expect(feed.flush() == Data([66]))
    }

    @Test("Appends between ticks feed once per frame")
    func framePacing() {
        var feed = FeedCoalescer()
        feed.append(Data([1, 2, 3]))
        feed.append(Data([4, 5]))
        feed.append(Data([6]))
        #expect(feed.flush() == Data([1, 2, 3, 4, 5, 6]))
        #expect(feed.flush() == nil)
    }

    @Test("Flushes never exceed the batch cap")
    func sizeCap() {
        var feed = FeedCoalescer(maxBatchBytes: 10, queueCapBytes: 100)
        feed.append(Data(repeating: 0x61, count: 25))
        #expect(feed.flush()?.count == 10)
        #expect(feed.flush()?.count == 10)
        #expect(feed.flush()?.count == 5)
        #expect(feed.flush() == nil)
        #expect(feed.isEmpty)
    }

    @Test("A split chunk resumes where it stopped")
    func splitResume() {
        var feed = FeedCoalescer(maxBatchBytes: 4, queueCapBytes: 100)
        feed.append(Data([1, 2, 3, 4, 5, 6]))
        #expect(feed.flush() == Data([1, 2, 3, 4]))
        #expect(feed.flush() == Data([5, 6]))
    }

    @Test("Full queue pauses, half drained resumes")
    func backpressure() {
        var feed = FeedCoalescer(maxBatchBytes: 10, queueCapBytes: 100)
        #expect(!feed.pauseRequested)
        feed.append(Data(repeating: 0x78, count: 100))
        #expect(feed.pauseRequested)
        #expect(feed.bufferedBytes == 100)
        _ = feed.flush()
        #expect(feed.pauseRequested)
        _ = feed.flush()
        _ = feed.flush()
        _ = feed.flush()
        _ = feed.flush()
        #expect(feed.bufferedBytes == 50)
        #expect(!feed.pauseRequested)
    }

    @Test("Empty appends and flushes are no-ops")
    func empty() {
        var feed = FeedCoalescer()
        feed.append(Data())
        #expect(feed.flush() == nil)
        #expect(feed.isEmpty)
        #expect(!feed.pauseRequested)
    }

    @Test("Byte order survives interleaved appends and flushes")
    func orderingPreserved() {
        var feed = FeedCoalescer(maxBatchBytes: 97, queueCapBytes: 1 << 20)
        var rng = DeterministicBytes()
        var expected = Data()
        var fed = Data()
        for i in 0..<500 {
            let chunk = rng.nextChunk(maxLength: 200)
            expected.append(chunk)
            feed.append(chunk)
            if i % 7 == 3, let batch = feed.flush() {
                fed.append(batch)
            }
        }
        while let batch = feed.flush() {
            fed.append(batch)
        }
        #expect(fed == expected)
        #expect(feed.isEmpty)
    }

    @Test("No bytes lost across pause and resume")
    func noLossAcrossBackpressure() {
        var feed = FeedCoalescer(maxBatchBytes: 64, queueCapBytes: 512)
        var rng = DeterministicBytes()
        var expected = Data()
        var fed = Data()
        var pauses = 0
        var resumes = 0
        var wasPaused = false
        for _ in 0..<200 {
            let chunk = rng.nextChunk(maxLength: 60)
            expected.append(chunk)
            feed.append(chunk)
            if feed.pauseRequested, !wasPaused {
                pauses += 1
            }
            wasPaused = feed.pauseRequested
            if feed.pauseRequested {
                while feed.pauseRequested, let batch = feed.flush() {
                    fed.append(batch)
                }
                resumes += 1
            }
            wasPaused = feed.pauseRequested
        }
        while let batch = feed.flush() {
            fed.append(batch)
        }
        #expect(fed == expected)
        #expect(pauses > 0)
        #expect(resumes > 0)
    }
}
