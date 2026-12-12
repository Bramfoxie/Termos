import Foundation
import Testing
@testable import TermosTerminal

@Suite("Local process IO")
struct LocalProcessIOTests {
    @Test("Echo round trip through cat")
    func echo() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        defer { io.close() }
        io.write(Data("hello-123\n".utf8))
        var received = Data()
        let deadline = Date().addingTimeInterval(5)
        while received.count < "hello-123\r\n".count, Date() < deadline {
            if let chunk = try await io.read() {
                received.append(chunk)
            }
        }
        let text = String(data: received, encoding: .utf8) ?? ""
        #expect(text.contains("hello-123"))
    }

    @Test("Exit code is reported when the child ends")
    func exitCode() async throws {
        let io = try LocalProcessIO(executable: "/usr/bin/true", args: [])
        defer { io.close() }
        while try await io.read() != nil {}
        let deadline = Date().addingTimeInterval(5)
        while io.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!io.isRunning)
        #expect(io.exitCode == 0)
    }

    @Test("A large single write arrives whole")
    func largeWrite() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("termos-largewrite-\(ProcessInfo.processInfo.processIdentifier).bin")
        try? FileManager.default.removeItem(at: url)
        // cat > file, so the file size proves every written byte arrived,
        // independent of echo output on the terminal side.
        let io = try LocalProcessIO(executable: "/bin/sh", args: ["-c", "cat > " + url.path])
        defer {
            io.close()
            try? FileManager.default.removeItem(at: url)
        }
        var line = Data(repeating: 0x41, count: 60)
        line.append(0x0A)
        var blob = Data()
        for _ in 0..<1024 {
            blob.append(line)
        }
        io.write(blob)
        let drain = Task<Void, Never> {
            while !Task.isCancelled {
                guard (try? await io.read()) != nil else { break }
            }
        }
        defer { drain.cancel() }
        var size = 0
        let deadline = Date().addingTimeInterval(20)
        while size < blob.count, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        }
        #expect(size == blob.count)
    }

    @Test("Read suspends until output arrives")
    func readSuspends() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        defer { io.close() }
        let reader = Task { try await io.read() }
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(!reader.isCancelled)
        io.write(Data("after-pause\n".utf8))
        let chunk = try await reader.value
        #expect(chunk.map { String(data: $0, encoding: .utf8)?.contains("after-pause") } == true)
    }
}
