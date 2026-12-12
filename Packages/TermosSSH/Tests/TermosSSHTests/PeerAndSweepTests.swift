@testable import TermosSSH
import Foundation
import Testing

@Suite("Askpass peers", .serialized)
struct AskPassServerTests {
    @Test("Matching token receives the responder answer")
    func goodToken() async throws {
        let directory = try TestSupport.makeDirectory(named: "askpass")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = AskPassServer(
            socketPath: "\(directory)/sock", tag: "t", token: "s3cret",
            answerTimeout: .seconds(10)) { _, _ in "hunter2" }
        try server.start()
        defer { server.stop() }
        let fd = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(fd) }
        let request = AskPassFraming.formatRequest(token: "s3cret", kind: "password", text: "prompt")
        try writeAll(fd: fd, request)
        let reply = readUntilEOF(fd: fd, timeout: 10)
        guard case .some(.some(let answer)) = AskPassFraming.parseAnswer(reply) else {
            Issue.record("expected a framed answer, got \(reply.count)B")
            return
        }
        #expect(answer == Data("hunter2".utf8))
    }

    @Test("Wrong token gets no answer")
    func badToken() async throws {
        let directory = try TestSupport.makeDirectory(named: "askpass")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = AskPassServer(
            socketPath: "\(directory)/sock", tag: "t", token: "s3cret",
            answerTimeout: .seconds(10)) { _, _ in "hunter2" }
        try server.start()
        defer { server.stop() }
        let fd = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(fd) }
        let request = AskPassFraming.formatRequest(token: "wrong", kind: "password", text: "prompt")
        try writeAll(fd: fd, request)
        let reply = readUntilEOF(fd: fd, timeout: 10)
        #expect(reply.isEmpty)
    }

    @Test("Oversize frame is refused without an answer")
    func oversizeFrame() async throws {
        let directory = try TestSupport.makeDirectory(named: "askpass")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = AskPassServer(
            socketPath: "\(directory)/sock", tag: "t", token: "s3cret",
            answerTimeout: .seconds(10)) { _, _ in "hunter2" }
        try server.start()
        defer { server.stop() }
        let fd = try unixConnect(path: "\(directory)/sock")
        defer { Darwin.close(fd) }
        var header = Data("v1\ns3cret\npassword\n5000000\n".utf8)
        header.append(Data(repeating: 0x41, count: 1024))
        try writeAll(fd: fd, header)
        let reply = readUntilEOF(fd: fd, timeout: 10)
        #expect(reply.isEmpty)
    }
}

@Suite("Stale sweep", .serialized)
struct StaleSweepTests {
    @Test("Sweep reclaims dead state and preserves live state")
    func sweep() async throws {
        let state = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let sockets = (state as NSString).appendingPathComponent("s")
        try FileManager.default.createDirectory(
            atPath: sockets, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let deadID = "abcdef"
        let deadDir = (state as NSString).appendingPathComponent("c-\(deadID)")
        try FileManager.default.createDirectory(atPath: deadDir, withIntermediateDirectories: true)
        try String(Int32.max).write(
            toFile: (deadDir as NSString).appendingPathComponent("master.pid"),
            atomically: true, encoding: .utf8)
        for name in ["cm-\(deadID)", "ap-\(deadID)", "ag-\(deadID)-t0"] {
            FileManager.default.createFile(
                atPath: (sockets as NSString).appendingPathComponent(name), contents: Data())
        }
        try String(Int32.max).write(
            toFile: (sockets as NSString).appendingPathComponent("ag-\(deadID)-t0.pid"),
            atomically: true, encoding: .utf8)
        let liveID = "123456"
        let liveDir = (state as NSString).appendingPathComponent("c-\(liveID)")
        try FileManager.default.createDirectory(atPath: liveDir, withIntermediateDirectories: true)
        let liveSocket = (sockets as NSString).appendingPathComponent("cm-\(liveID)")
        FileManager.default.createFile(atPath: liveSocket, contents: Data())
        OpenSSHConnection.markLive(liveDir)
        defer { OpenSSHConnection.markGone(liveDir) }
        let configuration = OpenSSHConfiguration(
            stateDirectory: state, askpassPath: "/usr/bin/ssh-askpass")
        await SSHStaleSweep.sweep(stateDirectory: state, configuration: configuration)
        #expect(!FileManager.default.fileExists(atPath: deadDir))
        #expect(FileManager.default.fileExists(atPath: liveDir))
        #expect(FileManager.default.fileExists(atPath: liveSocket))
        #expect(
            !FileManager.default.fileExists(
                atPath: (sockets as NSString).appendingPathComponent("cm-\(deadID)")))
        #expect(
            !FileManager.default.fileExists(
                atPath: (sockets as NSString).appendingPathComponent("ap-\(deadID)")))
    }
}

private func unixConnect(path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw TestError.socket }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    path.withCString { src in
        withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
            _ = strncpy(dst, src, cap - 1)
        }
    }
    let length = socklen_t(MemoryLayout<sa_family_t>.size + path.utf8.count + 1)
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
    }
    guard ok == 0 else {
        Darwin.close(fd)
        throw TestError.socket
    }
    return fd
}

private func writeAll(fd: Int32, _ data: Data) throws {
    var off = 0
    let bytes = [UInt8](data)
    while off < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
        if count < 0 {
            if errno == EINTR { continue }
            throw TestError.socket
        }
        off += count
    }
}

/// Reads until the peer closes or the timeout expires. A clean refusal
/// yields empty data; anything more means the server answered a rogue client.
private func readUntilEOF(fd: Int32, timeout: TimeInterval) -> Data {
    var out = Data()
    let deadline = Date().addingTimeInterval(timeout)
    var chunk = [UInt8](repeating: 0, count: 4096)
    while Date() < deadline {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 100) > 0 else { continue }
        let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, 4096) }
        if count <= 0 { return out }
        out.append(contentsOf: chunk[..<count])
    }
    return out
}
