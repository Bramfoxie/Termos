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
    @Test("Sweep preserves unknown and leased directories")
    func sweep() async throws {
        let state = try TestSupport.makeDirectory(named: "state")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let unknown = state + "/c-not-a-session"
        try SSHRuntimeValidation.prepareSocketDirectory(unknown)
        let live = state + "/c-1234567890123456"
        let lease = try RuntimeLease(directory: live)
        #expect(throws: SSHError.self) { try RuntimeLease(directory: live) }
        let configuration = OpenSSHConfiguration(stateDirectory: state, askpassPath: "/unused")
        await SSHStaleSweep.sweep(stateDirectory: state, configuration: configuration)
        withExtendedLifetime(lease) {
            #expect(FileManager.default.fileExists(atPath: live + "/owner"))
            #expect(FileManager.default.fileExists(atPath: unknown))
        }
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
