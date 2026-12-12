import Foundation
import Testing

@testable import TermosSSH

struct ProcessTests {
  @Test func blockedInput() async throws {
    let start = ContinuousClock.now
    await #expect(throws: SSHError.unknown(text: "Process timed out")) {
      try await ProcessRunner.run(
        path: "/bin/sleep", arguments: ["2"],
        stdin: Data(repeating: 42, count: 1_048_576), timeout: 0.1)
    }
    #expect(start.duration(to: .now) < .seconds(1))
  }

  @Test func finalOverflow() async throws {
    await #expect(throws: SSHError.unknown(text: "Process exceeded output limit")) {
      try await ProcessRunner.run(path: "/bin/echo", arguments: ["x"], outputLimit: 1)
    }
  }
}
