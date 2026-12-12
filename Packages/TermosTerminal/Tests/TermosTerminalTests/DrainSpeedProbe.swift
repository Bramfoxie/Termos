import Foundation
import Testing
@testable import TermosTerminal

@Suite("Drain speed probe")
struct DrainSpeedProbe {
    @Test("Time raw PTY drain of 50 MB")
    func drainSpeed() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let url = dir.appendingPathComponent("drain-50m-\(ProcessInfo.processInfo.processIdentifier).log")
        let line = Data(String(repeating: "a", count: 150).appending("\n").utf8)
        var total = 0
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
        }
        while total < 50_000_000 {
            try handle.write(contentsOf: line)
            total += line.count
        }
        try handle.close()
        let io = try LocalProcessIO(executable: "/bin/cat", args: [url.path])
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var bytes: UInt64 = 0
        while let chunk = try await io.read() {
            bytes += UInt64(chunk.count)
        }
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let seconds = Double(t1 &- t0) / 1_000_000_000
        print("DRAIN bytes=\(bytes) sec=\(String(format: "%.2f", seconds)) MiB/s=\(String(format: "%.1f", Double(bytes) / seconds / 1_048_576))")
        io.close()
        let expected = UInt64(total) + UInt64(total / 151)
        #expect(abs(Int64(bytes) - Int64(expected)) < 1024)
    }
}
