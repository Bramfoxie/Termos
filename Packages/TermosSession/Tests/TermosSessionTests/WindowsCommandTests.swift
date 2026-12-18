import Foundation
import TermosSSH
import Testing
@testable import TermosSession

struct WindowsCommandTests {
    @Test("The wrapper's command line needs no quoting in cmd.exe or PowerShell")
    func execLine() throws {
        try expectPlainPowerShell(WindowsCommandScript.execLine, script: WindowsCommandScript.wrapper)
        #expect(!WindowsCommandScript.execLine.contains("-InputFormat"))
    }

    @Test("The wrapper input carries the shell kind, its path and the command as base64 of UTF-8")
    func input() throws {
        let host = WindowsHost(shell: .cmd, shellPath: "C:\\Windows\\system32\\cmd.exe", oemCodePage: 866)
        let lines = WindowsCommandScript.input("dir \"C:\\Пользователи\" & whoami", host: host)
            .split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 4 && lines[3].isEmpty)
        #expect(lines[0] == "cmd")
        #expect(Data(base64Encoded: String(lines[1])) == Data("C:\\Windows\\system32\\cmd.exe".utf8))
        #expect(Data(base64Encoded: String(lines[2])) == Data("dir \"C:\\Пользователи\" & whoami".utf8))
        #expect(WindowsCommandScript.input("x", host: WindowsHost(shell: .pwsh)).hasPrefix("pwsh\n"))
    }

    @Test("The wrapper runs cmd.exe as /s /c and PowerShell with the command as its script")
    func wrapperText() {
        let wrapper = WindowsCommandScript.wrapper
        #expect(wrapper.contains(#"$i.Arguments='/s /c "'+$c+'"'"#))
        #expect(wrapper.contains("'-NonInteractive -OutputFormat Text -EncodedCommand '"))
        #expect(wrapper.contains("if($c.Length -le 8000){$b+=';'+$c;$c=''}"))
        #expect(wrapper.contains("$i.EnvironmentVariables['TERM']='dumb'"))
        #expect(wrapper.contains("termos-pgid "))
        #expect(wrapper.contains("'termos-exit '+$p.ExitCode"))
        #expect(wrapper.hasSuffix("exit $p.ExitCode"))
        #expect(!wrapper.contains("-NoProfile -NonInteractive -OutputFormat Text -EncodedCommand '"))
    }

    @Test("The exit status line is taken off the end of stderr, also when split across chunks")
    func exitTrailer() {
        var trailer = WindowsExitTrailer()
        #expect(trailer.feed(Data("error\r\n\u{1}termos-ex".utf8)) == Data("error\r\n".utf8))
        #expect(trailer.feed(Data("it -1073741510".utf8)) == Data())
        #expect(trailer.feed(Data("\n".utf8)) == Data())
        #expect(trailer.finish() == Data())
        #expect(trailer.status == -1073741510)

        var plain = WindowsExitTrailer()
        #expect(plain.feed(Data("a\u{1}b\n".utf8)) == Data("a\u{1}b\n".utf8))
        #expect(plain.feed(Data("\u{1}termos-exit 3".utf8)) == Data())
        #expect(plain.feed(Data(" more\n".utf8)) == Data("\u{1}termos-exit 3 more\n".utf8))
        #expect(plain.finish() == Data())
        #expect(plain.status == nil)

        var unfinished = WindowsExitTrailer()
        #expect(unfinished.feed(Data("\u{1}termos-exit 7".utf8)) == Data())
        #expect(unfinished.finish() == Data("\u{1}termos-exit 7".utf8))
        #expect(unfinished.status == nil)
    }

    @Test("The stop ends the process tree with taskkill and checks every process of it")
    func stop() {
        let script = WindowsCommandScript.stop(RemoteProcess(pid: 5120, leadsGroup: true))
        #expect(script.contains("$t=5120\n"))
        #expect(script.contains("taskkill.exe /T /F /PID $t"))
        #expect(script.contains("Stop-Process -Id $x -Force"))
        #expect(script.hasSuffix("exit 1"))
    }

    @Test("Windows output: UTF-8 passes, OEM bytes are decoded, split sequences wait for the rest")
    func decoding() {
        var decoder = WindowsOutputDecoder(codePage: 866)
        #expect(decoder.feed(Data("Привет\r\n".utf8)) == Data("Привет\r\n".utf8))
        #expect(decoder.feed(cp866Hello) == Data("Привет".utf8))
        let word = Array("Ж".utf8)
        #expect(decoder.feed(Data("a".utf8) + Data([word[0]])) == Data("a".utf8))
        #expect(decoder.feed(Data([word[1]]) + Data("b".utf8)) == Data("Жb".utf8))
        #expect(decoder.feed(Data([0xE2, 0x82])) == Data())
        #expect(decoder.finish() == Data("тВ".utf8))
        #expect(decoder.finish() == Data())
    }

    @Test("Without a known code page invalid bytes become replacement characters")
    func decodingWithoutCodePage() {
        var decoder = WindowsOutputDecoder(codePage: nil)
        #expect(decoder.feed(Data([0x41, 0xFF, 0x42])) == Data("A\u{FFFD}B".utf8))
        #expect(WindowsOutputDecoder.encoding(codePage: 65001) == .utf8)
        #expect(WindowsOutputDecoder.encoding(codePage: 1251) != nil)
        #expect(WindowsOutputDecoder.encoding(codePage: 0) == nil)
    }

    @Test("A split UTF-8 tail is found only for an incomplete sequence")
    func incompleteTail() {
        #expect(WindowsOutputDecoder.incompleteTail(Array("ab".utf8)) == 2)
        #expect(WindowsOutputDecoder.incompleteTail(Array("aЖ".utf8)) == 3)
        #expect(WindowsOutputDecoder.incompleteTail([0x61, 0xF0, 0x9F, 0x98]) == 1)
        #expect(WindowsOutputDecoder.incompleteTail([0x61, 0xF0, 0x9F, 0x98, 0x80]) == 5)
        #expect(WindowsOutputDecoder.incompleteTail([0x8F, 0xE0]) == 1)
    }

    @Test("The marker parser takes the Windows wrapper's report after OEM text and across chunks")
    func markerParser() {
        var parser = RemoteMarkerParser()
        let first = parser.feed(cp866Hello + Data("\r\n\u{1}termos-pg".utf8))
        #expect(first.output.isEmpty && first.decided == nil)
        let second = parser.feed(Data("id 5120 1\nerror\r\n".utf8))
        #expect(second.decided == .some(RemoteProcess(pid: 5120, leadsGroup: true)))
        #expect(second.output == cp866Hello + Data("\r\nerror\r\n".utf8))
        #expect(parser.feed(Data("later".utf8)).output == Data("later".utf8))
    }

    @Test("A malformed or missing report counts as no wrapper")
    func markerParserRejects() {
        var parser = RemoteMarkerParser()
        let bad = parser.feed(Data("\u{1}termos-pgid x 1\n".utf8))
        #expect(bad.decided == .some(nil))
        var silent = RemoteMarkerParser()
        #expect(silent.feed(Data("'powershell' is not recognized".utf8)).decided == nil)
        #expect(silent.end() == Data("'powershell' is not recognized".utf8))
    }
}

@MainActor
struct WindowsCommandSessionTests {
    let transport = FakeTransport()

    func engine() -> SessionEngine {
        SessionEngine(transport: transport, resolver: Fixture.resolver(), clock: TestClock())
    }

    func windowsSession() async throws -> (SessionEngine, CommandSession, FakeConnection) {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let connection = try #require(transport.last)
        connection.windowsProbe.set(windowsProbeOutput)
        return (engine, session, connection)
    }

    @Test("A Windows host runs the command under the PowerShell wrapper and decodes OEM output")
    func runs() async throws {
        let (engine, session, connection) = try await windowsSession()
        let stream = FakeExecStream(stdoutBytes: [cp866Hello, Data("\r\n".utf8)], stderrBytes: [Data("ошибка".utf8)], status: 1)
        connection.execHandler.set { _ in stream }
        let collected = Locked<[CommandOutputStream: Data]>([:])
        let status = try await session.run("whoami /?", sudoPassword: nil) { kind, chunk in
            collected.update { $0[kind, default: Data()].append(chunk) }
        }
        #expect(status == 1)
        #expect(collected.get()[.stdout] == Data("Привет\r\n".utf8))
        #expect(collected.get()[.stderr] == Data("ошибка".utf8))
        #expect(connection.streams.get().map(\.command) == [WindowsCommandScript.execLine])
        let host = WindowsHost(
            shell: .powershell, shellPath: "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", oemCodePage: 866)
        #expect(stream.input == WindowsCommandScript.input("whoami /?", host: host))
        #expect(stream.inputClosed.get())
        #expect(await session.platform() == .windows(host))
        #expect(await session.platformReport()?.osName == "Windows 11 Pro 24H2")
        #expect(engine.pool.platforms.platform(forHost: Fixture.hostID) == .windows(host))
        session.close()
    }

    @Test("The exit status the wrapper reports wins over the status of the channel")
    func reportedExitStatus() async throws {
        let (_, session, connection) = try await windowsSession()
        let stream = FakeExecStream(
            stdoutBytes: [Data("out".utf8)],
            stderrBytes: [Data("warn\n\u{1}termos-".utf8), Data("exit 3\n".utf8)], status: 1)
        connection.execHandler.set { _ in stream }
        let collected = Locked<[CommandOutputStream: Data]>([:])
        let status = try await session.run("exit 3", sudoPassword: nil) { kind, chunk in
            collected.update { $0[kind, default: Data()].append(chunk) }
        }
        #expect(status == 3)
        #expect(collected.get()[.stderr] == Data("warn\n".utf8))
        session.close()
    }

    @Test("The platform is probed once per connection")
    func probesOnce() async throws {
        let (_, session, connection) = try await windowsSession()
        connection.execHandler.set { _ in FakeExecStream() }
        _ = try await session.run("ver") { _ in }
        _ = try await session.run("ver") { _ in }
        let probes = connection.execs.get().filter { $0.command == PlatformProbe.windowsCommand }
        #expect(probes.count == 1)
        #expect(connection.execs.get().filter { $0.command == PlatformProbe.posixCommand }.count == 1)
        session.close()
    }

    @Test("A sudo password on a Windows host fails with a typed error before anything runs")
    func sudoUnsupported() async throws {
        let (_, session, connection) = try await windowsSession()
        await #expect(throws: CommandFailure.sudoUnsupported) {
            _ = try await session.run("sudo whoami", sudoPassword: "hunter2") { _, _ in }
        }
        #expect(connection.streams.get().isEmpty)
        #expect(!connection.execs.get().contains { $0.stdin.contains("hunter2") })
        session.close()
    }

    @Test("Cancelling a Windows command ends its process tree with taskkill")
    func cancel() async throws {
        let (_, session, connection) = try await windowsSession()
        let stream = FakeExecStream(hold: true)
        connection.execHandler.set { _ in stream }
        let run = Task { try await session.run("ping -t localhost") { _ in } }
        try #require(await eventually { connection.streams.get().count == 1 })
        try await Task.sleep(for: .milliseconds(30))
        run.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        let stop = PowerShell.commandLine(
            WindowsCommandScript.stop(RemoteProcess(pid: FakeExecStream.pid, leadsGroup: true)), readsInput: false)
        #expect(connection.execs.get().map(\.command).contains(stop))
        #expect(await eventually { stream.cancelled.get() })
        session.close()
    }

    @Test("An unconfirmed stop on Windows is reported as on POSIX")
    func unconfirmedStop() async throws {
        let (_, session, connection) = try await windowsSession()
        connection.scriptStatus.set(1)
        let stream = FakeExecStream(hold: true)
        connection.execHandler.set { _ in stream }
        let run = Task { try await session.run("ping -t localhost") { _ in } }
        try #require(await eventually { connection.streams.get().count == 1 })
        try await Task.sleep(for: .milliseconds(30))
        run.cancel()
        await #expect(throws: CommandFailure.stopUnconfirmed) { _ = try await run.value }
        session.close()
    }

    @Test("A POSIX host is probed with one exec and keeps the /bin/sh wrapper")
    func posixUnchanged() async throws {
        let engine = engine()
        let session = engine.commandSession(for: .host(Fixture.hostID))
        try await session.connect()
        let connection = try #require(transport.last)
        connection.execHandler.set { _ in FakeExecStream() }
        _ = try await session.run("true") { _ in }
        #expect(connection.streams.get().map(\.command) == [RemoteCommandScript.execLine])
        #expect(connection.execs.get().map(\.command) == [PlatformProbe.posixCommand])
        #expect(await session.platformReport() == PlatformReport(platform: .posix, osName: "Fake OS 1.0"))
        session.close()
    }
}
