import Foundation
import TermosAI
import TermosSession
import Testing
@testable import TermosApp

@MainActor
@Suite("AI on Windows hosts", .removesDefaultsSuites, .serialized)
struct AIWindowsTests {
    nonisolated static let probe = """
        termos-windows\r
        parent=powershell.exe\r
        parentpath=C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\r
        defaultshell=\r
        product=Windows 10 Pro\r
        display=24H2\r
        build=26100\r
        type=Client\r
        oemcp=866\r

        """

    /// "Привет" in code page 866.
    nonisolated static let oemHello = Data([0x8F, 0xE0, 0xA8, 0xA2, 0xA5, 0xE2])

    @Test func windowsHostsNameTheirShellAndReturnDecodedOutput() async throws {
        let rig = try await AIRig.make()
        rig.transport.windowsProbe.set(Self.probe)
        let host = try await rig.host("win")
        rig.transport.execHandler.set { _ in FakeExecStream(stdout: [Self.oemHello, Data("\r\n".utf8)]) }

        let connected = try await rig.client.call("ssh_connect", ["host_id": host.id.uuidString])
        #expect(connected.string("platform") == "windows")
        #expect(connected.string("shell") == "powershell")
        #expect(connected.string("os") == "Windows 11 Pro 24H2")
        let session = try #require(connected.string("session_id").flatMap(UUID.init(uuidString:)))

        let run = try await rig.run(session, "whoami")
        #expect(!run.isError)
        #expect(run.string("output") == "Привет\r\n")
        #expect(run.string("shell") == "powershell")
        let commands = rig.transport.connections.get().flatMap { $0.streams.get().map(\.command) }
        #expect(commands == [WindowsCommandScript.execLine])

        let described = try await rig.client.call("get_host", ["host_id": host.id.uuidString])
        #expect(described.string("platform") == "windows")
        #expect(described.string("shell") == "powershell")
        await rig.stop()
    }

    @Test func sudoOnAWindowsHostFailsWithoutSendingThePassword() async throws {
        let rig = try await AIRig.make()
        rig.transport.windowsProbe.set(Self.probe)
        let host = try await rig.host("win", password: "hunter2")
        let session = try await rig.connect(host)

        let result = try await rig.run(session, "sudo whoami")
        #expect(result.isError)
        #expect(result.text.contains("Windows"))
        let connections = rig.transport.connections.get()
        #expect(connections.allSatisfy { $0.streams.get().isEmpty })
        #expect(!connections.flatMap { $0.streams.get() }.contains { String(decoding: $0.stream.stdin.get(), as: UTF8.self).contains("hunter2") })
        await rig.stop()
    }

    @Test func aPOSIXHostReportsItsPlatform() async throws {
        let rig = try await AIRig.make()
        let host = try await rig.host("linux")
        let connected = try await rig.client.call("ssh_connect", ["host_id": host.id.uuidString])
        #expect(connected.string("platform") == "posix")
        #expect(connected.string("shell") == "posix")
        #expect(connected.string("os") == "Test Linux 1")
        await rig.stop()
    }

    @Test func platformsMapFromTheProbeAndFromOSNames() {
        #expect(AIRemotePlatform(RemotePlatform.posix) == .posix)
        #expect(AIRemotePlatform(RemotePlatform.windows(WindowsHost(shell: .pwsh))) == .windows(.pwsh))
        #expect(AIRemotePlatform(RemotePlatform.unknown) == nil)
        #expect(AIRemotePlatform(os: "Windows Server 2022 Datacenter") == .windows(nil))
        #expect(AIRemotePlatform(os: "Debian GNU/Linux 12") == .posix)
        #expect(AIRemotePlatform(os: "") == nil)
    }
}
