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
        for await chunk in io.output {
            received.append(chunk)
            if received.count >= "hello-123\r\n".count || Date() > deadline {
                break
            }
        }
        let text = String(data: received, encoding: .utf8) ?? ""
        #expect(text.contains("hello-123"))
    }

    @Test("Exit code is reported when the child ends")
    func exitCode() async throws {
        let io = try LocalProcessIO(executable: "/usr/bin/true", args: [])
        defer { io.close() }
        for await _ in io.output {}
        let deadline = Date().addingTimeInterval(5)
        while io.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!io.isRunning)
        #expect(io.exitCode == 0)
    }

    @Test("Pause stops delivery, resume restarts it")
    func pauseResume() async throws {
        let io = try LocalProcessIO(executable: "/bin/cat", args: [])
        defer { io.close() }
        io.write(Data("before-pause\n".utf8))
        var iterator = io.output.makeAsyncIterator()
        var first = Data()
        let deadline = Date().addingTimeInterval(5)
        while first.isEmpty, Date() < deadline {
            if let chunk = await iterator.next() {
                first.append(chunk)
            }
        }
        #expect(!first.isEmpty)
        io.setOutputPaused(true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        io.write(Data("while-paused\n".utf8))
        try? await Task.sleep(nanoseconds: 300_000_000)
        io.setOutputPaused(false)
        var rest = Data()
        let deadline2 = Date().addingTimeInterval(5)
        while !String(data: rest, encoding: .utf8).map({ $0.contains("while-paused") })!, Date() < deadline2 {
            if let chunk = await iterator.next() {
                rest.append(chunk)
            }
        }
        #expect(String(data: rest, encoding: .utf8)?.contains("while-paused") == true)
    }
}
