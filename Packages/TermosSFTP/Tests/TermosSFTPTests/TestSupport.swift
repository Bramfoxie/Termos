import Foundation
import Testing

@testable import TermosSFTP

func sftpTestsRoot() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 {
        url.deleteLastPathComponent()
    }
    return url.appendingPathComponent(".agents/temp/sftp-tests", isDirectory: true)
}

func withTemporaryDirectory(
    _ name: String, perform body: (URL) async throws -> Void
) async throws {
    let root = sftpTestsRoot()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let dir = root.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir)
}

func withSFTPClient(perform body: (SFTPClient, URL) async throws -> Void) async throws {
    try await withTemporaryDirectory("sftp") { dir in
        let channel = try ProcessSFTPChannel(
            executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server")
        )
        let client = SFTPClient(channel: channel)
        try await client.start()
        do {
            try await body(client, dir)
        } catch {
            await client.close()
            await channel.close()
            throw error
        }
        await client.close()
        await channel.close()
    }
}

func remoteChild(_ dir: URL, _ name: String) -> String {
    dir.appendingPathComponent(name).path
}

func writeLocalFile(at url: URL, bytes: Data) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try bytes.write(to: url, options: .atomic)
}
