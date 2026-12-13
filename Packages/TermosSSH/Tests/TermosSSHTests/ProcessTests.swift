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

  @Test func timeoutEndsChildIgnoringTermination() async throws {
    let root = try TestSupport.makeDirectory(named: "stubborn")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let marker = root + "/pid"
    let start = ContinuousClock.now
    await #expect(throws: SSHError.unknown(text: "Process timed out")) {
      try await ProcessRunner.run(
        path: "/bin/sh",
        arguments: ["-c", "trap '' TERM; /bin/sleep 30 & echo $! > \"$0\"; wait", marker],
        timeout: 0.3)
    }
    #expect(start.duration(to: .now) < .seconds(3))
    let pid = try #require(Int32(try String(contentsOfFile: marker, encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(await processEnds(pid, within: .seconds(2)))
  }

  @Test func stopEndsSupervisedGroupIgnoringTermination() async throws {
    let root = try TestSupport.makeDirectory(named: "group")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let lease = try RuntimeLease(directory: root + "/lease")
    let marker = root + "/pid"
    let child = try await SupervisedChild.launch(
      helper: try TestSupport.askpassPath(),
      argv: ["/bin/sh", "-c", "trap '' TERM; /bin/sleep 30 & echo $! > \"$0\"; wait", marker],
      environment: [:], lease: lease)
    let end = ContinuousClock.now + .seconds(5)
    while (try? String(contentsOfFile: marker, encoding: .utf8))?.hasSuffix("\n") != true,
      ContinuousClock.now < end
    {
      try await Task.sleep(for: .milliseconds(10))
    }
    let grandchild = try #require(Int32(try String(contentsOfFile: marker, encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines)))
    let start = ContinuousClock.now
    await child.stop()
    #expect(start.duration(to: .now) < .seconds(3))
    #expect(await processEnds(child.pid, within: .seconds(2)))
    #expect(await processEnds(grandchild, within: .seconds(2)))
  }

  @Test(arguments: [false, true], [false, true])
  func stopEndsGroupAfterLeaderExits(attached: Bool, killSupervisorFirst: Bool) async throws {
    let root = try TestSupport.makeDirectory(named: "leader")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let lease = try RuntimeLease(directory: root + "/lease")
    let marker = root + "/pid"
    let script = #"/bin/sh -c 'trap "" TERM; echo $$ > "$1"; exec /bin/sleep 10' sh "$1" & wait"#
    let proc = try SpawnedProcess(
      path: try TestSupport.askpassPath(),
      arguments: [attached ? "--supervise-io" : "--supervise", String(getpid()), "/bin/sh", "-c", script, "sh", marker],
      environment: [:], pipeStdout: true, pipeStderr: true, pipeStdin: !attached, lease: lease)
    defer { _ = proc.child.terminateBlocking() }
    let end = ContinuousClock.now + .seconds(5)
    var descendant: ProcessIdentity?
    while descendant == nil, ContinuousClock.now < end {
      if let text = try? String(contentsOfFile: marker, encoding: .utf8),
        let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
      {
        descendant = ProcessIdentity.lookup(pid)
      }
      if descendant == nil { try await Task.sleep(for: .milliseconds(10)) }
    }
    let identity = try #require(descendant)
    defer { if identity.isAlive { kill(identity.pid, SIGKILL) } }
    try #require(identity.isAlive)
    if killSupervisorFirst {
      try #require(kill(proc.pid, SIGKILL) == 0)
      _ = await proc.child.join()
      try #require(identity.isAlive)
    }
    #expect(await proc.child.terminate() != nil)
    #expect(!identity.isAlive)
  }

  @Test func stopEndsChildOfStoppedSupervisor() async throws {
    let root = try TestSupport.makeDirectory(named: "stopped")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let lease = try RuntimeLease(directory: root + "/lease")
    let child = try await SupervisedChild.launch(
      helper: try TestSupport.askpassPath(), argv: ["/bin/sleep", "30"], environment: [:], lease: lease)
    try #require(kill(child.supervisorPID, SIGSTOP) == 0)
    let start = ContinuousClock.now
    await child.stop()
    #expect(start.duration(to: .now) < .seconds(3))
    #expect(await processEnds(child.supervisorPID, within: .seconds(2)))
    #expect(await processEnds(child.pid, within: .seconds(2)))
  }

  @Test func outputBudgetCoversBothStreams() async throws {
    await #expect(throws: SSHError.unknown(text: "Process exceeded output limit")) {
      try await ProcessRunner.run(
        path: "/bin/sh", arguments: ["-c", "head -c 5000 /dev/zero; head -c 5000 /dev/zero >&2"],
        timeout: 5, outputLimit: 8192)
    }
    let fits = try await ProcessRunner.run(
      path: "/bin/sh", arguments: ["-c", "head -c 4000 /dev/zero; head -c 4000 /dev/zero >&2"],
      timeout: 5, outputLimit: 8192)
    #expect(fits.stdout.count + fits.stderr.count == 8000)
  }

  @Test func finalOverflow() async throws {
    await #expect(throws: SSHError.unknown(text: "Process exceeded output limit")) {
      try await ProcessRunner.run(path: "/bin/echo", arguments: ["x"], outputLimit: 1)
    }
  }
}

/// True once pid no longer names a process, zombies included.
func processEnds(_ pid: pid_t, within period: Duration) async -> Bool {
  let end = ContinuousClock.now + period
  while ContinuousClock.now < end {
    if ProcessIdentity.lookup(pid) == nil { return true }
    try? await Task.sleep(for: .milliseconds(20))
  }
  return ProcessIdentity.lookup(pid) == nil
}

extension ProcessTests {
  @Test func unreapedChildIsNotAlive() async throws {
    var pid: pid_t = 0
    var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
    defer { free(argv[0]) }
    try #require(posix_spawn(&pid, "/usr/bin/true", nil, nil, &argv, nil) == 0)
    let identity = ProcessIdentity(pid: pid, parent: getpid(), seconds: 0, micros: 0)
    let end = ContinuousClock.now + .seconds(5)
    var info = siginfo_t()
    // WNOWAIT leaves the child a zombie, as a killed master is before its
    // supervisor reaps it.
    while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0, info.si_pid == 0,
      ContinuousClock.now < end
    {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(info.si_pid == pid)
    #expect(ProcessIdentity.lookup(pid) == nil)
    #expect(!identity.isAlive)
    var status: Int32 = 0
    #expect(waitpid(pid, &status, 0) == pid)
  }
}

struct PTYTests {
  @Test func cancelledReadAllowsAnotherReader() async throws {
    let shell = try OpenSSHShell(argv: ["/bin/cat"], environment: [:], cols: 80, rows: 24)
    let first = Task { try await shell.read() }
    let end = ContinuousClock.now + .seconds(2)
    while !shell.hasPendingRead, ContinuousClock.now < end { await Task.yield() }
    try #require(shell.hasPendingRead)
    first.cancel()
    let cancelled = try #require(await SessionTests.within(5) { try await first.value })
    #expect(throws: CancellationError.self) { try cancelled.get() }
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

  @Test func cancelledExitWaitLeavesShellRunning() async throws {
    let shell = try OpenSSHShell(
      argv: ["/bin/sleep", "10"], environment: [:], cols: 80, rows: 24)
    let wait = try #require(await SessionTests.within(2) {
      let waiter = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await shell.waitForExit()
      }
      return await waiter.value
    })
    #expect(try wait.get() == -1)
    #expect(shell.ownsDescriptor)
    await shell.close()
    #expect(await shell.waitForExit() != -1)
  }

  @Test func childrenInheritOnlyStandardDescriptors() async throws {
    let leaked = (0..<3).map { index -> Int32 in
      let fd = open("/dev/null", O_RDONLY)
      defer { close(fd) }
      return fcntl(fd, F_DUPFD, 40 + Int32(index) * 7)
    }
    defer { for fd in leaked { close(fd) } }
    try #require(leaked.allSatisfy { $0 >= 40 })
    func listed(_ output: String) -> Set<Int32> {
      Set(output.split(whereSeparator: { $0.isWhitespace }).compactMap { Int32($0) })
    }
    let spawned = try await ProcessRunner.run(path: "/bin/ls", arguments: ["/dev/fd"], timeout: 5)
    #expect(listed(String(decoding: spawned.stdout, as: UTF8.self)).isDisjoint(with: leaked))
    let shells = try await withThrowingTaskGroup(of: String.self) { group in
      for _ in 0..<8 {
        group.addTask {
          let shell = try OpenSSHShell(argv: ["/bin/ls", "/dev/fd"], environment: [:], cols: 80, rows: 24)
          var output = Data()
          let end = ContinuousClock.now + .seconds(5)
          while ContinuousClock.now < end, case .chunk(let data) = await SessionTests.readSoon(shell, timeout: 5) {
            output.append(data)
          }
          await shell.close()
          return String(decoding: output, as: UTF8.self)
        }
      }
      return try await group.reduce(into: [String]()) { $0.append($1) }
    }
    for output in shells {
      let fds = listed(output)
      #expect(fds.contains(0))
      #expect(fds.isDisjoint(with: leaked))
    }
  }

  @Test func concurrentShellWritesDoNotInterleave() async throws {
    let root = try TestSupport.makeDirectory(named: "pty-write")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let file = root + "/out"
    let shell = try OpenSSHShell(
      argv: ["/bin/sh", "-c", "stty raw -echo; echo ready; exec cat > \"$0\"", file],
      environment: [:], cols: 80, rows: 24)
    var banner = ""
    let end = ContinuousClock.now + .seconds(5)
    while !banner.contains("ready"), ContinuousClock.now < end,
      case .chunk(let data) = await SessionTests.readSoon(shell, timeout: 5)
    {
      banner += String(decoding: data, as: UTF8.self)
    }
    try #require(banner.contains("ready"))
    let size = 256 * 1024
    let first = Data(repeating: UInt8(ascii: "a"), count: size)
    let second = Data(repeating: UInt8(ascii: "b"), count: size)
    async let one: Void = shell.write(first)
    async let two: Void = shell.write(second)
    _ = try await (one, two)
    let deadline = ContinuousClock.now + .seconds(10)
    var written = Data()
    while written.count < 2 * size, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
      written = FileManager.default.contents(atPath: file) ?? Data()
    }
    await shell.close()
    #expect(written == first + second || written == second + first)
  }

  @Test func shellRejectsWritesPastItsQueueLimit() async throws {
    let shell = try OpenSSHShell(
      argv: ["/bin/sh", "-c", "stty raw -echo; printf ready; exec /bin/sleep 30"],
      environment: [:], cols: 80, rows: 24)
    do {
      var banner = Data()
      await SessionTests.readUntil(
        shell, timeout: 5, predicate: { $0 == "ready" }, transcript: &banner)
      try #require(banner == Data("ready".utf8))
      try await assertWriteQueueLimit(count: { shell.queuedWriteCount }, write: { try await shell.write($0) })
    } catch {
      await shell.close()
      throw error
    }
    await shell.close()
  }

  @Test func execStreamRejectsWritesPastItsQueueLimit() async throws {
    let process = try SpawnedProcess(
      path: "/bin/sleep", arguments: ["30"], environment: [:],
      pipeStdout: true, pipeStderr: true, pipeStdin: true, buffered: true)
    let stream = OpenSSHExecStream(process: process, classify: { .success($0) })
    do {
      try await assertWriteQueueLimit(count: { stream.queuedWriteCount }, write: { try await stream.write($0) })
    } catch {
      await stream.cancel()
      throw error
    }
    await stream.cancel()
  }

  private func assertWriteQueueLimit(
    count: @Sendable () -> Int, write: @escaping @Sendable (Data) async throws -> Void
  ) async throws {
    let payload = Data(count: 4 * 1024 * 1024)
    let tasks = (0...64).map { _ in Task { try await write(payload) } }
    defer { for task in tasks { task.cancel() } }
    let deadline = ContinuousClock.now + .seconds(5)
    while count() < 64, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(count() == 64)
    let result = try #require(await SessionTests.within(2) { try await write(payload) })
    #expect(throws: SSHError.unknown(text: "Write queue full")) { try result.get() }
    for task in tasks { task.cancel() }
    for task in tasks { _ = await task.result }
    #expect(count() == 0)
  }

  @Test func invalidDimensions() {
    for n in [0, 65536, Int.max] {
      #expect(throws: SSHError.self) {
        try OpenSSHShell(argv: ["/usr/bin/true"], environment: [:], cols: n, rows: 24)
      }
    }
  }
}
