import Foundation

/// Coalesces terminal output bytes into bounded parser slices.
///
/// Bytes arrive off the main thread in arbitrary chunks. The session appends
/// each chunk and delivers slices while the frame budget allows. When
/// buffered bytes reach the cap the reader waits; it resumes once the
/// buffer drains below half. No decoding happens here: the queue holds raw
/// bytes end to end.
struct FeedCoalescer {
    /// Largest single batch handed to the terminal, in bytes.
    let maxBatchBytes: Int
    /// Buffered bytes that request a source pause.
    let queueCapBytes: Int

    private var storage = Data()
    var bufferedBytes: Int { storage.count }
    /// Whether the source should stay paused right now.
    private(set) var pauseRequested = false

    init(maxBatchBytes: Int = 256 * 1024, queueCapBytes: Int = 1 << 20) {
        self.maxBatchBytes = maxBatchBytes
        self.queueCapBytes = queueCapBytes
    }

    var isEmpty: Bool {
        bufferedBytes == 0
    }

    mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        storage.append(chunk)
        if bufferedBytes >= queueCapBytes {
            pauseRequested = true
        }
    }

    /// Returns up to `maxBatchBytes` in arrival order, or nil when empty.
    /// A batch returned here is the coalesced unit the byte tap observes.
    mutating func flush() -> Data? {
        guard bufferedBytes > 0 else { return nil }
        let size = min(bufferedBytes, maxBatchBytes)
        let batch: Data
        if size == bufferedBytes {
            batch = storage
            storage = Data()
        } else {
            batch = storage.subdata(in: 0..<size)
            storage.removeSubrange(0..<size)
        }
        if pauseRequested, bufferedBytes <= queueCapBytes / 2 {
            pauseRequested = false
        }
        return batch
    }
}
