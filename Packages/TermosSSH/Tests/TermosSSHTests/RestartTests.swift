@testable import TermosSSH
import Foundation
import Testing
import XCTest

@Suite("App crash and restart", .serialized)
struct RestartTests {
    private func probePath() throws -> String {
        let probe = (try skipIfMissingAskpass() as NSString).deletingLastPathComponent + "/TermosSSHProbe"
        guard FileManager.default.isExecutableFile(atPath: probe) else {
            throw XCTSkip("TermosSSHProbe is not built at \(probe)")
        }
        return probe
    }

    private func descendants(of root: pid_t) async throws -> [(identity: ProcessIdentity, args: String)] {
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
        var pending = children[root] ?? []
        var found: [(ProcessIdentity, String)] = []
        while let pid = pending.popLast() {
            pending += children[pid] ?? []
            if let identity = ProcessIdentity.lookup(pid) { found.append((identity, arguments[pid] ?? "")) }
        }
        return found
    }

    private func connectionDirectories(_ state: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: state)) ?? []).filter { $0.hasPrefix("c-") }
    }

    @Test("App death ends the routed processes", arguments: [false, true])
    func crashAndRestart(established: Bool) async throws {
        let askpass = try skipIfMissingAskpass()
        let probe = try probePath()
        let keys = try SharedKeys.shared.get()
        let jump = try TestServer(authorizedKeys: [keys.ed25519Pub])
        defer { jump.stop() }
        try jump.start()
        let target = try TestServer(
            authorizedKeys: [keys.ed25519Pub], authenticationMethods: established ? "any" : "publickey,password")
        defer { target.stop() }
        try target.start()
        let root = try TestSupport.makeDirectory(named: "restart")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let state = root + "/state"
        try FileManager.default.createDirectory(
            atPath: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let keyFile = root + "/key"
        FileManager.default.createFile(
            atPath: keyFile, contents: Data(keys.ed25519PEM.utf8), attributes: [.posixPermissions: 0o600])

        let app = try SpawnedProcess(
            path: probe,
            arguments: [probe, state, askpass, String(jump.port), String(target.port), keyFile]
                + (established ? ["established"] : []),
            environment: nil, pipeStdout: true, pipeStderr: false, pipeStdin: false)
        defer { _ = app.child.terminateBlocking() }
        let output = try #require(app.output?.fileDescriptor)
        var transcript = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        let ready = ContinuousClock.now + .seconds(30)
        while !String(decoding: transcript, as: UTF8.self).contains("waiting"), app.isRunning,
            ContinuousClock.now < ready
        {
            let n = Darwin.read(output, &buffer, buffer.count)
            if n > 0 { transcript.append(contentsOf: buffer[..<n]) } else { try await Task.sleep(for: .milliseconds(20)) }
        }
        try #require(String(decoding: transcript, as: UTF8.self).contains("waiting"))

        let children = try await descendants(of: app.pid)
        let masters = children.filter { $0.args.hasPrefix("/usr/bin/ssh ") }
        #expect(masters.count >= 2, "jump and target masters: \(children.map(\.args))")
        if established {
            #expect(masters.contains { $0.args.contains("-tt") })
            #expect(masters.contains { $0.args.contains("printf ready") })
        } else {
            #expect(children.contains { $0.args.hasPrefix("/usr/bin/ssh-agent") }, "\(children.map(\.args))")
        }
        #expect(masters.contains { $0.args.contains("-W") })
        #expect(!connectionDirectories(state).isEmpty)

        Darwin.kill(app.pid, SIGKILL)
        let end = ContinuousClock.now + .seconds(5)
        while app.isRunning, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(app.child.pollExit() == 128 + SIGKILL)
        while children.contains(where: { $0.identity.isAlive }), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
        for child in children {
            #expect(!child.identity.isAlive, "survived parent death: \(child.args)")
        }

        let transport = OpenSSHTransport(
            configuration: OpenSSHConfiguration(stateDirectory: state, askpassPath: askpass))
        let connection = try await transport.connect(
            to: SSHEndpoint(host: "127.0.0.1", port: jump.port, username: ProcessInfo.processInfo.userName),
            credentials: [.privateKey(pem: keys.ed25519PEM, passphrase: nil)],
            jumpHosts: [],
            promptHandler: acceptHostKeys())
        #expect(connectionDirectories(state).count == 1)
        #expect(try await connection.exec("echo restarted", stdin: nil).stdoutText == "restarted\n")
        await connection.close()
        #expect(connectionDirectories(state).isEmpty)
    }
}
