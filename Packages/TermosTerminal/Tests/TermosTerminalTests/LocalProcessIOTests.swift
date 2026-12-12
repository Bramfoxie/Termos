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
