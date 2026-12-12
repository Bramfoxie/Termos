@testable import TermosSSH
import Foundation
import Testing

@Suite("Command building")
struct CommandBuilderTests {
    let endpoint = SSHEndpoint(host: "127.0.0.1", port: 22239, username: "tester")
    let secretPassword = "s3cr3t-pw-value"
    let secretPassphrase = "pp-9182-secret"
    let secretPEM = "-----BEGIN OPENSSH PRIVATE KEY-----\nSECRETKEYDATA\n-----END KEY-----"

    @Test("Master argv carries control socket and no secrets")
    func masterArguments() {
        let argv = SSHCommandBuilder.masterArguments(
            sshPath: "/usr/bin/ssh", configFile: "/tmp/x/cfg", controlSocket: "/tmp/x/cm",
            alias: "target")
        #expect(argv.first == "/usr/bin/ssh")
        #expect(argv.contains("-N"))
        #expect(argv.contains("ControlMaster=yes"))
        #expect(argv.contains("ControlPath=\"/tmp/x/cm\""))
        #expect(argv.contains("--"))
        #expect(argv.last == "target")
        assertNoSecrets(argv.joined(separator: " "))
    }

    @Test("Remote command stays one argv string")
    func execSingleCommandString() {
        let command = "sh -c 'echo on-out; echo on-err >&2; exit 41'"
        let argv = SSHCommandBuilder.execArguments(
            sshPath: "/usr/bin/ssh", configFile: "/tmp/x/cfg", controlSocket: "/tmp/x/cm",
            alias: "target", command: command)
        #expect(argv.last == command)
        #expect(argv.contains("BatchMode=yes"))
        #expect(argv.firstIndex(of: "--")! < argv.firstIndex(of: "target")!)
        #expect(argv.firstIndex(of: "target")! < argv.firstIndex(of: command)!)
    }

    @Test("Shell argv requests a forced tty through the master")
    func shellArguments() {
        let argv = SSHCommandBuilder.shellArguments(
            sshPath: "/usr/bin/ssh", configFile: "/tmp/x/cfg", controlSocket: "/tmp/x/cm",
            alias: "target")
        #expect(argv.contains("-tt"))
        #expect(argv.contains("ControlMaster=no"))
        #expect(argv.firstIndex(of: "--")! < argv.firstIndex(of: "target")!)
        #expect(argv.last == "target")
    }

    @Test("Environment is hermetic and English")
    func environment() {
        let base = SSHCommandBuilder.baseEnvironment(home: "/tmp/state", sshDirectory: "/usr/bin")
        #expect(base["LC_ALL"] == "C")
        #expect(base["HOME"] == "/tmp/state")
        #expect(base["SSH_AUTH_SOCK"] == "")
        #expect(base["DISPLAY"] == nil)
        #expect(base["SSH_ASKPASS"] == nil)
        let full = SSHCommandBuilder.askpassEnvironment(
            base: base, askpassPath: "/tmp/termos-askpass", socketPath: "/tmp/x/ap.sock")
        #expect(full["SSH_ASKPASS_REQUIRE"] == "force")
        #expect(full["TERMOS_ASKPASS_SOCK"] == "/tmp/x/ap.sock")
        for (_, value) in full {
            assertNoSecrets(value)
        }
    }

    @Test("Config chains jumps and keeps secrets out")
    func configWithJumps() {
        let hosts = [
            SSHHostBlock(
                alias: "jh-0", hostName: "127.0.0.1", port: 22240, user: "hopper",
                identityAgent: "/tmp/x/agent-0.sock", identitiesOnly: false,
                preferredAuthentications: "publickey", proxyJump: nil),
            SSHHostBlock(
                alias: "target", hostName: "127.0.0.1", port: 22239, user: "tester",
                identityAgent: "/tmp/x/agent-1.sock", identitiesOnly: false,
                preferredAuthentications: "publickey", proxyJump: "jh-0"),
        ]
        let config = SSHConfigBuilder.config(
            hosts: hosts, knownHosts: "/tmp/state/kh", globalKnownHosts: "/tmp/state/gh")
        #expect(config.contains("ProxyJump \"jh-0\""))
        #expect(config.contains("IdentityAgent \"/tmp/x/agent-0.sock\""))
        #expect(config.contains("UserKnownHostsFile \"/tmp/state/kh\""))
        #expect(config.contains("GlobalKnownHostsFile \"/tmp/state/gh\""))
        #expect(config.contains("-F /dev/null") == false)
        #expect(config.contains("StrictHostKeyChecking ask"))
        assertNoSecrets(config)
    }

    @Test("Slave blocks carry no identity material")
    func slaveBlocks() {
        let hosts = [
            SSHHostBlock(
                alias: "target", hostName: "127.0.0.1", port: 22239, user: "tester",
                identityAgent: "/tmp/x/agent.sock", identitiesOnly: false,
                preferredAuthentications: "publickey", proxyJump: "jh-0",
                slave: true)
        ]
        let config = SSHConfigBuilder.config(
            hosts: hosts, knownHosts: "/tmp/state/kh", globalKnownHosts: "/tmp/state/gh")
        #expect(config.contains("IdentityFile none"))
        #expect(config.contains("IdentitiesOnly yes"))
        #expect(config.contains("BatchMode yes"))
        #expect(config.contains("PubkeyAuthentication no"))
        #expect(config.contains("PasswordAuthentication no"))
        #expect(!config.contains("IdentityAgent"))
        #expect(!config.contains("ProxyJump"))
        #expect(!config.contains("PreferredAuthentications"))
    }

    @Test("Generated config parses under ssh -G")
    func configParses() throws {
        let dir = try TestSupport.makeDirectory(named: "cfg")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let hosts = [
            SSHHostBlock(
                alias: "jh-0", hostName: "127.0.0.1", port: 22240, user: "hopper",
                identityAgent: nil, identitiesOnly: true,
                preferredAuthentications: "password", proxyJump: nil),
            SSHHostBlock(
                alias: "target", hostName: "example.com", port: 22239, user: "tester",
                identityAgent: "/tmp/x/agent.sock", identitiesOnly: false,
                preferredAuthentications: "publickey", proxyJump: "jh-0"),
        ]
        let config = SSHConfigBuilder.config(
            hosts: hosts, knownHosts: "\(dir)/kh", globalKnownHosts: "\(dir)/gh")
        try config.write(toFile: "\(dir)/cfg", atomically: true, encoding: .utf8)
        let result = try runSSHConfigCheck(config: "\(dir)/cfg", alias: "target")
        #expect(result.exitCode == 0)
        let text = String(data: result.stdout, encoding: .utf8) ?? ""
        #expect(text.contains("hostname example.com"))
        #expect(text.contains("user tester"))
        #expect(text.contains("port 22239"))
        #expect(text.contains("proxyjump"))
        #expect(text.contains("jh-0"))
        #expect(text.contains("userknownhostsfile \(dir)/kh"))
        #expect(text.contains("stricthostkeychecking ask"))
        #expect(text.contains("passwordauthentication yes"))
        let slave = SSHConfigBuilder.config(
            hosts: hosts.map { block -> SSHHostBlock in
                var copy = block
                copy.slave = true
                return copy
            }, knownHosts: "\(dir)/kh", globalKnownHosts: "\(dir)/gh")
        try slave.write(toFile: "\(dir)/scfg", atomically: true, encoding: .utf8)
        let slaveResult = try runSSHConfigCheck(config: "\(dir)/scfg", alias: "target")
        let slaveText = String(data: slaveResult.stdout, encoding: .utf8) ?? ""
        #expect(slaveResult.exitCode == 0)
        #expect(slaveText.contains("batchmode yes"))
        #expect(slaveText.contains("identitiesonly yes"))
        #expect(!slaveText.contains("identityagent "))
    }

    func runSSHConfigCheck(config: String, alias: String) throws -> CompletedProcessForTest {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var argv = SSHCommandBuilder.masterArguments(
            sshPath: "/usr/bin/ssh", configFile: config, controlSocket: "/tmp/a b/s", alias: alias)
        argv[0] = "-G"
        task.arguments = argv
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        return CompletedProcessForTest(
            exitCode: task.terminationStatus,
            stdout: out.fileHandleForReading.readDataToEndOfFile())
    }

    struct CompletedProcessForTest: Sendable {
        var exitCode: Int32
        var stdout: Data
    }

    func assertNoSecrets(_ text: String) {
        #expect(!text.contains(secretPassword))
        #expect(!text.contains(secretPassphrase))
        #expect(!text.contains(secretPEM))
    }
}

@Suite("Control paths")
struct ControlPathTests {
    let endpoint = SSHEndpoint(host: "127.0.0.1", port: 22239, username: "tester")

    @Test("Socket path stays short")
    func shortSocketPath() {
        let paths = SSHConnectionPaths.make(
            stateDirectory: "/tmp/termos-state", endpoint: endpoint)
        #expect(paths.controlSocket.count == "/tmp/termos-state".count + 21)
        #expect(paths.askpassSocket.count == "/tmp/termos-state".count + 21)
        #expect(paths.agentSocket(tag: "t3").count == "/tmp/termos-state".count + 24)
        #expect(paths.controlSocket.count <= 80)
        #expect(paths.configFile.hasPrefix(paths.directory))
    }

    @Test("Socket paths stay short under a long state directory")
    func shortSocketPathLongState() {
        let state = "/tmp/" + String(repeating: "d", count: 60)
        let paths = SSHConnectionPaths.make(stateDirectory: state, endpoint: endpoint)
        #expect(paths.controlSocket.count == state.count + 21)
        #expect(paths.askpassSocket.count < 104)
        #expect(paths.agentSocket(tag: "t11").count < 104)
    }

    @Test("Sockets live inside the per-connection directory")
    func socketsInsideConnectionDirectory() {
        let paths = SSHConnectionPaths.make(stateDirectory: "/tmp/s", endpoint: endpoint)
        #expect(paths.controlSocket.hasPrefix(paths.directory))
        #expect(paths.askpassSocket.hasPrefix(paths.directory))
        #expect(paths.agentSocket(tag: "t0").hasPrefix(paths.directory))
        #expect(paths.configFile.hasPrefix(paths.directory))
    }

    @Test("Names are unique and filesystem-safe")
    func uniqueNames() {
        let first = SSHConnectionPaths.make(stateDirectory: "/tmp/s", endpoint: endpoint)
        let second = SSHConnectionPaths.make(stateDirectory: "/tmp/s", endpoint: endpoint)
        #expect(first.directory != second.directory)
        #expect(first.controlSocket != second.controlSocket)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-/_ .")
        for path in [first.controlSocket, first.configFile, first.askpassSocket] {
            #expect(path.unicodeScalars.allSatisfy { allowed.contains($0) })
        }
    }

    @Test("Known hosts live outside the per-connection directory")
    func sharedKnownHosts() {
        let paths = SSHConnectionPaths.make(stateDirectory: "/tmp/s", endpoint: endpoint)
        #expect(paths.knownHosts == "/tmp/s/kh")
        #expect(!paths.knownHosts.hasPrefix(paths.directory))
    }
}
