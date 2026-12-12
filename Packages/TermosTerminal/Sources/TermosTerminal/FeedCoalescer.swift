import Foundation

/// Coalesces terminal output bytes into frame sized batches.
///
/// Bytes arrive off the main thread in arbitrary chunks. The session appends
/// each chunk and drains at most one batch per display frame, so the
/// terminal parses once per frame instead of once per network packet. When
/// buffered bytes reach the cap the session pauses the source; it resumes
/// once the buffer drains below half. No decoding happens here: the queue
/// holds raw bytes end to end.
struct FeedCoalescer {
    /// Largest single batch handed to the terminal, in bytes.
    let maxBatchBytes: Int
    /// Buffered bytes that request a source pause.
    let queueCapBytes: Int

    private var chunks: [Data] = []
    private var head = 0
    private(set) var bufferedBytes = 0
    /// Whether the source should stay paused right now.
    private(set) var pauseRequested = false

    init(maxBatchBytes: Int = 4 * 1024 * 1024, queueCapBytes: Int = 8 * 1024 * 1024) {
        self.maxBatchBytes = maxBatchBytes
        self.queueCapBytes = queueCapBytes
    }

    var isEmpty: Bool {
        bufferedBytes == 0
    }

    mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        chunks.append(chunk)
        bufferedBytes += chunk.count
        if bufferedBytes >= queueCapBytes {
            pauseRequested = true
        }
    }

    /// Returns up to `maxBatchBytes` in arrival order, or nil when empty.
    /// A batch returned here is the coalesced unit the byte tap observes.
    mutating func flush() -> Data? {
        guard bufferedBytes > 0 else { return nil }
        var batch = Data()
        batch.reserveCapacity(min(maxBatchBytes, bufferedBytes))
        while batch.count < maxBatchBytes, head < chunks.count {
            let room = maxBatchBytes - batch.count
            let piece = chunks[head]
            if piece.count <= room {
                batch.append(piece)
                bufferedBytes -= piece.count
                head += 1
            } else {
                batch.append(piece.prefix(room))
                chunks[head] = piece.dropFirst(room) as Data
                bufferedBytes -= room
                break
            }
        }
        if head > 64, head * 2 > chunks.count {
            chunks.removeFirst(head)
            head = 0
        }
        if pauseRequested, bufferedBytes <= queueCapBytes / 2 {
            pauseRequested = false
        }
        return batch
    }
}
