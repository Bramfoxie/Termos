import Foundation
import Testing

@testable import TermosSFTP

func sftpTestsRoot() throws -> URL {
    // Walk up from this source file to the workspace root, which holds
    // Packages/TermosSFTP. Fixed depth counts break silently when files
    // move, so search for the marker instead.
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    while url.pathComponents.count > 1 {
        let marker = url.appendingPathComponent("Packages/TermosSFTP")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        {
            return url.appendingPathComponent(".agents/temp/sftp-tests", isDirectory: true)
        }
        url.deleteLastPathComponent()
    }
    throw NSError(
        domain: "TermosSFTPTests",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Workspace root not found above \(#filePath)"]
    )
}

/// A run that was killed leaves its directories behind. They are removed
/// once per process when they are older than an hour, so no other run is
/// affected.
private let removeStaleTestDirectories: Void = {
    guard let root = try? sftpTestsRoot() else {
        return
    }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names {
        let url = root.appendingPathComponent(name)
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        if let modified = values?.contentModificationDate, Date().timeIntervalSince(modified) > 3600 {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
    }
}()

func withTemporaryDirectory(
    _ name: String, perform body: (URL) async throws -> Void
) async throws {
    let root = try sftpTestsRoot()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    _ = removeStaleTestDirectories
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
