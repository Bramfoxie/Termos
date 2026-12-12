import Foundation
import Testing

@testable import TermosSSH

struct ProcessTests {
  @Test func attachedChildDiesWithParent() async throws {
    let root = try TestSupport.makeDirectory(named: "parent")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let marker = root + "/pid"
    let script = """
      "$1" --supervise-io $$ /bin/sh -c 'echo $$ > "$1"; exec /bin/sleep 30' sh "$2" &
      while [ ! -s "$2" ]; do :; done
      kill -KILL $$
      """
    let result = try await ProcessRunner.run(
      path: "/bin/sh", arguments: ["-c", script, "sh", try TestSupport.askpassPath(), marker],
      timeout: 5)
    #expect(result.exitCode == 128 + SIGKILL)
    let text = try String(contentsOfFile: marker, encoding: .utf8)
    let pid = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
  }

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
  @Test func cancelledReadAllowsAnotherReader() async throws {
    let shell = try OpenSSHShell(argv: ["/bin/cat"], environment: [:], cols: 80, rows: 24)
    let first = Task { try await shell.read() }
    let end = ContinuousClock.now + .seconds(2)
    while !shell.hasPendingRead, ContinuousClock.now < end { await Task.yield() }
    #expect(shell.hasPendingRead)
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    try await shell.write(Data("next\n".utf8))
    let next = await SessionTests.readSoon(shell, timeout: 2)
    await shell.close()
    guard case .chunk(let data) = next else {
      Issue.record("PTY stopped reading after cancellation")
      return
    }
    #expect(String(decoding: data, as: UTF8.self).contains("next"))
  }

  @Test func closingSupervisedShellReapsChild() async throws {
    let root = try TestSupport.makeDirectory(named: "pty")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let lease = try RuntimeLease(directory: root + "/lease")
    let shell = try OpenSSHShell(
      argv: ["/bin/sh", "-c", "echo $$; exec /bin/sleep 30"], environment: [:],
      cols: 80, rows: 24,
      supervision: ChildSupervision(helper: try TestSupport.askpassPath(), lease: lease))
    let first = await SessionTests.readSoon(shell, timeout: 5)
    await shell.close()
    guard case .chunk(let output) = first else {
      Issue.record("Shell did not report the child PID")
      return
    }
    let text = String(decoding: output, as: UTF8.self)
    let pid = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) == -1 && errno == ESRCH)
  }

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
