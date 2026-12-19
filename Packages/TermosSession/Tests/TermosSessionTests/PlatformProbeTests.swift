import Foundation
import TermosSSH
import TermosStore
import Testing
@testable import TermosSession

/// Bytes of "Привет" in code page 866, the Russian OEM code page.
let cp866Hello = Data([0x8F, 0xE0, 0xA8, 0xA2, 0xA5, 0xE2])

let windowsProbeOutput = """
    termos-windows\r
    parent=powershell.exe\r
    parentpath=C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\r
    defaultshell=C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\r
    product=Windows 10 Pro\r
    display=24H2\r
    release=2009\r
    build=26100\r
    type=Client\r
    oemcp=866\r

    """

/// Checks that `line` runs `script` through `powershell -EncodedCommand` with nothing that
/// cmd.exe or PowerShell would parse as an operator.
func expectPlainPowerShell(_ line: String, script: String) throws {
    #expect(line.hasPrefix("powershell -NoProfile -NonInteractive "))
    #expect(!line.contains(where: { "&|<>^\"'%;`$(){}".contains($0) }))
    // cmd.exe accepts at most 8191 characters in a command line.
    #expect(line.count < 8191)
    let encoded = try #require(line.split(separator: " ").last)
    let bytes = try #require(Data(base64Encoded: String(encoded)))
    #expect(String(data: bytes, encoding: .utf16LittleEndian) == script)
}

struct PlatformProbeTests {
    @Test("The POSIX probe gives the OS name after its marker line")
    func posix() throws {
        let parsed = try #require(PlatformProbe.parsePOSIX("termos-posix Linux\nUbuntu 24.04.1 LTS\n"))
        #expect(parsed.name == "Ubuntu 24.04.1 LTS")
        #expect(!parsed.emulated)
        let mac = try #require(PlatformProbe.parsePOSIX("motd line\ntermos-posix Darwin\nmacOS 26.1\n"))
        #expect(mac.name == "macOS 26.1")
        let endeavour = try #require(PlatformProbe.parsePOSIX(
            "termos-posix Linux\nEndeavourOS\ntermos-id=endeavouros\ntermos-idlike=arch\n"))
        #expect(endeavour.name == "EndeavourOS")
        #expect(endeavour.osID == "endeavouros")
        #expect(endeavour.idLike == "arch")
    }

    @Test("A POSIX layer on Windows counts as emulated, and output without the marker as no answer")
    func posixEdges() {
        #expect(PlatformProbe.parsePOSIX("termos-posix MINGW64_NT-10.0-26100\nMINGW64_NT-10.0 3.5\n")?.emulated == true)
        #expect(PlatformProbe.parsePOSIX("termos-posix CYGWIN_NT-10.0\n")?.emulated == true)
        #expect(PlatformProbe.parsePOSIX("Ubuntu 24.04\n") == nil)
        #expect(PlatformProbe.parsePOSIX("") == nil)
    }

    @Test("The Windows probe names the shell, its path, the OEM code page and the OS")
    func windowsPowerShell() throws {
        let report = try #require(PlatformProbe.parseWindows(windowsProbeOutput))
        let host = try #require(report.platform.windows)
        #expect(host.shell == .powershell)
        #expect(host.shellPath == "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
        #expect(host.oemCodePage == 866)
        #expect(report.osName == "Windows 11 Pro 24H2")
    }

    @Test("The parent process decides the shell; the registry and then cmd.exe are fallbacks")
    func windowsShells() {
        func shell(_ fields: String) -> WindowsShell? {
            PlatformProbe.parseWindows("termos-windows\n" + fields)?.platform.windows?.shell
        }
        #expect(shell("parent=cmd.exe\nparentpath=C:\\Windows\\system32\\cmd.exe\n") == .cmd)
        #expect(shell("parent=pwsh.exe\n") == .pwsh)
        #expect(shell("parent=CMD.EXE\n") == .cmd)
        #expect(shell("parent=\ndefaultshell=C:\\Program Files\\PowerShell\\7\\pwsh.exe\n") == .pwsh)
        #expect(shell("parent=\ndefaultshell=\n") == .cmd)
        #expect(shell("parent=sshd-session.exe\n") == .cmd)
        #expect(shell("parent=bash.exe\n") == nil)
        #expect(PlatformProbe.parseWindows("'powershell' is not recognized\n") == nil)
        let bare = PlatformProbe.parseWindows("termos-windows\nparent=cmd.exe\n")?.platform.windows
        #expect(bare?.shellPath == "cmd.exe")
        #expect(bare?.oemCodePage == nil)
    }

    @Test("Windows names: 11 from the build number, servers without the feature update")
    func windowsNames() {
        #expect(PlatformProbe.windowsName(["product": "Windows 10 Pro", "display": "22H2", "build": "19045", "type": "Client"])
            == "Windows 10 Pro 22H2")
        #expect(PlatformProbe.windowsName(["product": "Windows 10 Enterprise", "display": "", "release": "1809", "build": "17763"])
            == "Windows 10 Enterprise 1809")
        #expect(PlatformProbe.windowsName(["product": "Windows 10 Home", "display": "23H2", "build": "22631"])
            == "Windows 11 Home 23H2")
        #expect(PlatformProbe.windowsName(
            ["product": "Windows Server 2022 Datacenter", "display": "21H2", "build": "20348", "type": "Server"])
            == "Windows Server 2022 Datacenter")
        #expect(PlatformProbe.windowsName(["product": "Windows Server 2019 Standard", "type": "Server Core"])
            == "Windows Server 2019 Standard")
        #expect(PlatformProbe.windowsName(["product": ""]) == nil)
    }

    @Test("Shell names are read from paths and file names")
    func shellNames() {
        #expect(PlatformProbe.shellNamed("C:\\Windows\\System32\\cmd.exe") == .cmd)
        #expect(PlatformProbe.shellNamed("C:/Program Files/PowerShell/7/pwsh.exe") == .pwsh)
        #expect(PlatformProbe.shellNamed("powershell") == .powershell)
        #expect(PlatformProbe.shellNamed("bash.exe") == nil)
    }

    @Test("Probe command lines hold nothing that cmd.exe or PowerShell would parse as an operator")
    func commandLines() throws {
        #expect(PlatformProbe.posixCommand == "sh -s")
        try expectPlainPowerShell(PlatformProbe.windowsCommand, script: PlatformProbe.windowsScript)
        #expect(PlatformProbe.windowsCommand.contains("-InputFormat None"))
    }
}

@MainActor
struct WindowsTerminalTests {
    @Test("A terminal tab on Windows records the Windows name and ends its startup command with CR")
    func windowsTab() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let hosts = LiveHostRepository(container: container, secretStore: InMemorySecretStore())
        let host = try await hosts.create(
            NewHost(id: Fixture.hostID, label: "win", hostname: "10.0.4.20", startupCommand: "cd C:\\work"))
        let transport = FakeTransport()
        transport.windowsProbe.set(windowsProbeOutput)
        let engine = SessionEngine(transport: transport, resolver: Fixture.resolver(), hosts: hosts, clock: TestClock())
        let reports = Locked(0)
        engine.onHostRecordChanged = { _ in reports.update { $0 += 1 } }
        let session = engine.open(.host(host.id))
        #expect(await eventually { reports.get() == 2 })
        #expect(session.detectedOS == "Windows 11 Pro 24H2")
        #expect(try await hosts.get(host.id).detectedOS == "Windows 11 Pro 24H2")
        let shell = try #require(transport.last?.shells.get().first)
        #expect(shell.writtenText == "cd C:\\work\r")
        #expect(engine.pool.platforms.platform(forHost: host.id)?.windows?.shell == .powershell)
        let probes = transport.last?.execs.get().map(\.command) ?? []
        #expect(probes == [PlatformProbe.posixCommand, PlatformProbe.windowsCommand])
        engine.close(session)
    }

    @Test("A POSIX tab keeps LF after its startup command and probes with one exec")
    func posixTab() async throws {
        let container = try makeStoreContainer(inMemory: true)
        let hosts = LiveHostRepository(container: container, secretStore: InMemorySecretStore())
        let host = try await hosts.create(
            NewHost(id: Fixture.hostID, label: "lin", hostname: "10.0.4.21", startupCommand: "cd /srv"))
        let transport = FakeTransport()
        let engine = SessionEngine(transport: transport, resolver: Fixture.resolver(), hosts: hosts, clock: TestClock())
        let session = engine.open(.host(host.id))
        #expect(await eventually { session.detectedOS == "Fake OS 1.0" })
        #expect(transport.last?.shells.get().first?.writtenText == "cd /srv\n")
        #expect(transport.last?.execs.get().map(\.command) == [PlatformProbe.posixCommand])
        #expect(engine.pool.platforms.platform(forHost: host.id) == .posix)
        engine.close(session)
    }

    @Test("A terminal tab ends its startup command with CR on Windows")
    func lineEnds() {
        #expect(Session.lineEnd(windows: true) == "\r")
        #expect(Session.lineEnd(windows: false) == "\n")
        #expect(Session.namesWindows("Windows 11 Pro 24H2"))
        #expect(!Session.namesWindows("Ubuntu 24.04"))
    }
}
