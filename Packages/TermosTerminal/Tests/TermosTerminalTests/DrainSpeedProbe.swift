import Foundation
import Testing
@testable import TermosTerminal
@testable import TermosTerminalSupport

@Suite("Drain speed probe")
struct DrainSpeedProbe {
    @Test("Time raw PTY drain of 50 MB")
    func drainSpeed() async throws {
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c",
            "exec /bin/dd if=/dev/zero bs=65536 count=768 2>/dev/null"])
        defer { io.close() }
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var bytes: UInt64 = 0
        while let chunk = try await io.read() {
            guard chunk == Data(count: chunk.count) else {
                Issue.record("Unexpected nonzero byte")
                return
            }
            bytes += UInt64(chunk.count)
        }
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let seconds = Double(t1 &- t0) / 1_000_000_000
        print("DRAIN bytes=\(bytes) sec=\(String(format: "%.2f", seconds)) MiB/s=\(String(format: "%.1f", Double(bytes) / seconds / 1_048_576))")
        #expect(bytes == 48 << 20)
    }
}
