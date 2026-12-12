@testable import TermosSSH
import Foundation
import Testing
import XCTest

enum TestSupport {
    static func workspaceTempRoot() -> String {
        if let override = ProcessInfo.processInfo.environment["TERMOS_TEST_TMP"],
            !override.isEmpty
        {
            return override
        }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 {
            url.deleteLastPathComponent()
        }
        return url.appendingPathComponent(".agents/temp/ssh").path
    }

    static func makeDirectory(prefix: String) throws -> String {
        let root = workspaceTempRoot()
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var template = (root + "/" + prefix + "XXXXXX").utf8CString
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let directory = mkdtemp(buffer.baseAddress) else { throw TestError.socket }
            return String(cString: directory)
        }
    }

    static func makeDirectory(named _: String) throws -> String {
        try makeDirectory(prefix: "t")
    }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestError.socket }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw TestError.socket }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { throw TestError.socket }
        return Int(CFSwapInt16BigToHost(out.sin_port))
    }

    static func askpassPath() throws -> String {
        if let override = ProcessInfo.processInfo.environment["TERMOS_ASKPASS_PATH"],
            !override.isEmpty
        {
            return override
        }
        let file = #filePath
        let testsDir = (file as NSString).deletingLastPathComponent
        let suiteDir = (testsDir as NSString).deletingLastPathComponent
        let packageDir = (suiteDir as NSString).deletingLastPathComponent
        let built = (packageDir as NSString).appendingPathComponent(".build/debug/termos-askpass")
        guard FileManager.default.isExecutableFile(atPath: built) else {
            throw TestError.missingAskpass(built)
        }
        return built
    }

    static func waitForPort(_ port: Int, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = CFSwapInt16HostToBig(UInt16(port))
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            Darwin.close(fd)
            if connected == 0 { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    static func acceptsIPv6(_ port: Int) -> Bool {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = UInt16(port).bigEndian
        addr.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
    }

    /// Processes whose arguments name `path` or whose working directory is
    /// inside it. Every supervised ssh child runs in its connection directory.
    static func processesReferencing(_ path: String) async throws -> [String] {
        let result = try await ProcessRunner.run(
            path: "/bin/ps",
            arguments: ["/bin/ps", "-Ao", "pid=,args="],
            timeout: 15)
        let text = String(data: result.stdout, encoding: .utf8) ?? ""
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return text.components(separatedBy: "\n").filter { line in
            if line.contains(path) { return true }
            guard let pid = Int32(line.trimmingCharacters(in: .whitespaces).prefix { $0 != " " }),
                let cwd = workingDirectory(of: pid)
            else { return false }
            return cwd == resolved || cwd.hasPrefix(resolved + "/")
        }
    }

    static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Arguments of pid and all of its descendants.
    static func processTree(_ root: pid_t) async throws -> [String] {
        let result = try await ProcessRunner.run(
            path: "/bin/ps", arguments: ["/bin/ps", "-Ao", "pid=,ppid=,args="], timeout: 15)
        var children: [pid_t: [pid_t]] = [:]
        var arguments: [pid_t: String] = [:]
        for line in String(decoding: result.stdout, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = pid_t(fields[0]), let parent = pid_t(fields[1]) else { continue }
            children[parent, default: []].append(pid)
            arguments[pid] = String(fields[2])
        }
        var pending = [root]
        var out: [String] = []
        while let pid = pending.popLast() {
            if let args = arguments[pid] { out.append(args) }
            pending += children[pid] ?? []
        }
        return out
    }
}

enum TestError: Error {
    case socket
    case missingAskpass(String)
}

final class SharedKeys: @unchecked Sendable {
    static let shared = SharedKeys()

    private let lock = NSLock()
    private var keys: Set?

    struct Set: Sendable {
        var ed25519PEM: String
        var ed25519Pub: String
        var ecdsaPEM: String
        var ecdsaPub: String
        var rsaPEM: String
        var rsaPub: String
        var protectedPEM: String
        var protectedPub: String
        var passphrase: String
    }

    func get() throws -> Set {
        try lock.withLock {
            if let keys { return keys }
            let dir = try TestSupport.makeDirectory(named: "keys")
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try generate(in: dir)
            let loaded = try load(directory: dir)
            keys = loaded
            return loaded
        }
    }

    private func keygen(_ args: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw TestError.socket }
    }

    private func generate(in dir: String) throws {
        try keygen(["-t", "ed25519", "-f", "\(dir)/id_ed", "-N", "", "-C", "test", "-q"])
        try keygen(["-t", "ecdsa", "-b", "521", "-f", "\(dir)/id_ec", "-N", "", "-C", "test", "-q"])
        try keygen(["-t", "rsa", "-b", "3072", "-f", "\(dir)/id_rsa", "-N", "", "-C", "test", "-q"])
        try keygen([
            "-t", "ed25519", "-f", "\(dir)/id_prot", "-N", "test-pass-1", "-C", "test", "-q",
        ])
    }

    private func load(directory dir: String) throws -> Set {
        func read(_ name: String) throws -> String {
            try String(contentsOfFile: "\(dir)/\(name)", encoding: .utf8)
        }
        return Set(
            ed25519PEM: try read("id_ed"),
            ed25519Pub: try read("id_ed.pub"),
            ecdsaPEM: try read("id_ec"),
            ecdsaPub: try read("id_ec.pub"),
            rsaPEM: try read("id_rsa"),
            rsaPub: try read("id_rsa.pub"),
            protectedPEM: try read("id_prot"),
            protectedPub: try read("id_prot.pub"),
            passphrase: "test-pass-1")
    }
}

final class TestServer: @unchecked Sendable {
    let directory: String
    private(set) var port: Int
    let logPath: String
    private var daemon: SpawnedProcess?
    private let ipv6: Bool
    private var hostKeys: [String]
    private let options: [String]

    /// `hostKeys` names ssh-keygen key types; each gets a host_<type> file.
    init(authorizedKeys: [String], preferredPort: Int? = nil, ipv6: Bool = false,
         multipleAlgorithms: Bool = false, hostKeys: [String]? = nil,
         authenticationMethods: String = "any", allowTCPForwarding: Bool = true,
         extraOptions: [String] = []) throws {
        self.ipv6 = ipv6
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else {
            throw XCTSkip("sshd is not available at /usr/sbin/sshd")
        }
        self.hostKeys = hostKeys ?? (multipleAlgorithms ? ["ecdsa", "ed25519"] : ["ed25519"])
        options = [
            "AuthenticationMethods \(authenticationMethods)",
            "AllowTcpForwarding \(allowTCPForwarding ? "yes" : "no")",
        ] + extraOptions
        let directory = try TestSupport.makeDirectory(named: "sshd")
        self.directory = directory
        logPath = "\(directory)/sshd.log"
        do {
            port = try preferredPort ?? TestSupport.freePort()
            for type in self.hostKeys { try Self.generateHostKey(type, in: directory) }
            try authorizedKeys.joined(separator: "\n").write(
                toFile: "\(directory)/authorized_keys", atomically: true, encoding: .utf8)
            try writeConfig()
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
    }

    private static func generateHostKey(_ type: String, in directory: String) throws {
        let name = "\(directory)/host_\(type == "ed25519" ? "ed" : type == "ecdsa" ? "ec" : type)"
        for file in [name, name + ".pub"] { try? FileManager.default.removeItem(atPath: file) }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        task.arguments = ["-t", type, "-f", name, "-N", "", "-q"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw TestError.socket }
    }

    private func writeConfig() throws {
        let keys = hostKeys.map {
            "HostKey \(directory)/host_\($0 == "ed25519" ? "ed" : $0 == "ecdsa" ? "ec" : $0)"
        }
        let config = ([
            "Port \(port)",
            "ListenAddress \(ipv6 ? "::1" : "127.0.0.1")",
        ] + keys + [
            "PidFile \(directory)/sshd.pid",
            "AuthorizedKeysFile \(directory)/authorized_keys",
            "StrictModes no",
            "PasswordAuthentication yes",
            "KbdInteractiveAuthentication yes",
            "UsePAM no",
            "PubkeyAuthentication yes",
            "UseDNS no",
            "Subsystem sftp internal-sftp",
        ] + options).joined(separator: "\n") + "\n"
        try config.write(toFile: "\(directory)/sshd_config", atomically: true, encoding: .utf8)
    }

    /// The port changes only on the first start; a restart that cannot bind
    /// the same port fails instead of moving the endpoint under test.
    func start() throws {
        let config = "\(directory)/sshd_config"
        let movable = daemon == nil && !started
        for attempt in 0..<5 {
            try? FileManager.default.removeItem(atPath: "\(directory)/sshd.pid")
            let proc = try SpawnedProcess(path: "/usr/sbin/sshd",
                arguments: ["-D", "-f", config, "-E", logPath], environment: nil,
                pipeStdout: false, pipeStderr: false, pipeStdin: false)
            daemon = proc
            let deadline = Date().addingTimeInterval(5)
            while proc.isRunning, Date() < deadline {
                if let pid = try? String(contentsOfFile: "\(directory)/sshd.pid", encoding: .utf8),
                    pid.trimmingCharacters(in: .whitespacesAndNewlines) == String(proc.pid),
                    (ipv6 ? TestSupport.acceptsIPv6(port) : TestSupport.waitForPort(port, timeout: 0.2)), proc.isRunning
                {
                    started = true
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            killDaemon()
            guard attempt < 4, logTail().contains("Address already in use") else { break }
            if movable {
                port = try TestSupport.freePort()
                try writeConfig()
            } else {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        throw TestError.socket
    }

    private var started = false

    deinit { stop() }

    func stop() {
        killDaemon()
        try? FileManager.default.removeItem(atPath: directory)
    }

    func rotateHostKey() throws {
        killDaemon()
        try Self.generateHostKey("ed25519", in: directory)
        try start()
    }

    /// Restarts the daemon with these host key types, generating missing keys.
    func setHostKeys(_ types: [String]) throws {
        killDaemon()
        for type in types where !hostKeys.contains(type) { try Self.generateHostKey(type, in: directory) }
        hostKeys = types
        try writeConfig()
        try start()
    }

    private func killDaemon() {
        guard let daemon else { return }
        daemon.kill()
        #expect(daemon.waitForExit() >= 0)
        self.daemon = nil
    }

    func hostPublicKey() throws -> String {
        try String(contentsOfFile: "\(directory)/host_ed.pub", encoding: .utf8)
    }

    func logTail() -> String {
        (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
    }
}

func skipIfMissingAskpass() throws -> String {
    do {
        return try TestSupport.askpassPath()
    } catch TestError.missingAskpass(let path) {
        throw XCTSkip("termos-askpass is not built at \(path)")
    }
}
