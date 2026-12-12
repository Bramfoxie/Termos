import Foundation
import Testing

@testable import TermosSSH

struct ProcessTests {
  @Test func simultaneousInputAndOverflow() async throws {
    await #expect(throws: SSHError.unknown(text: "Process exceeded output limit")) {
      try await ProcessRunner.run(
        path: "/bin/sh", arguments: ["-c", "head -c 1000000 /dev/zero && cat"],
        stdin: Data(repeating: 42, count: 1_048_576), timeout: 2, outputLimit: 1024)
    }
  }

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

struct PTYTests {
  @Test func naturalEOF() async throws {
    let shell = try OpenSSHShell(argv: ["/usr/bin/true"], environment: [:], cols: 80, rows: 24)
    #expect(await shell.waitForExit() == 0)
    #expect(try await shell.read() == nil)
    #expect(!shell.ownsDescriptor)
    await shell.close()
  }

  @Test func invalidDimensions() {
    for n in [0, 65536, Int.max] {
      #expect(throws: SSHError.self) {
        try OpenSSHShell(argv: ["/usr/bin/true"], environment: [:], cols: n, rows: 24)
      }
    }
  }
}
