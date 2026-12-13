import Foundation
import Testing

@testable import TermosSFTP

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var highest = 0

    var value: Int { lock.withLock { current } }
    var maximum: Int { lock.withLock { highest } }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            current += 1
            highest = max(highest, current)
            return current
        }
    }

    func raise(to candidate: Int) {
        lock.withLock { highest = max(highest, candidate) }
    }
}

/// A client on a MemoryServer and an empty local directory.
func withTransfer(
    _ server: MemoryServer = MemoryServer(),
    configuration: SFTPClientConfiguration = SFTPClientConfiguration(),
    perform body: (SFTPClient, MemoryServer, URL) async throws -> Void
) async throws {
    try await withTemporaryDirectory("transfer") { dir in
        try await withMemoryClient(server, configuration: configuration) { client, server in
            try await body(client, server, dir)
        }
    }
}

func localMode(_ url: URL) throws -> UInt32 {
    let values = try FileManager.default.attributesOfItem(atPath: url.path)
    return (values[.posixPermissions] as? NSNumber)?.uint32Value ?? 0
}

func localNames(_ url: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
}

func readRequest(_ request: MemoryServer.Request) -> (offset: UInt64, length: UInt32)? {
    guard request.type == SFTPPacketType.read.rawValue else {
        return nil
    }
    var reader = SFTPReader(request.body)
    guard (try? reader.readStringBytes()) != nil, let offset = try? reader.readUInt64(),
        let length = try? reader.readUInt32()
    else {
        return nil
    }
    return (offset, length)
}

func remoteTemporaryNames(_ server: MemoryServer) -> [String] {
    server.nodes.keys.map(\.string).filter { $0.hasSuffix(".sftp-part") }
}

extension MemoryServer {
    func remoteMode(_ path: String) -> UInt32? {
        entry(path)?.mode
    }
}

func localCreationMask(_ directory: URL) throws -> UInt32 {
    try LocalDirectory.open(path: directory.path).creationMask()
}
