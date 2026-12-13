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

/// Every test process works in its own directory below the shared root,
/// named after its process identifier. When a process starts it removes the
/// directories of processes that no longer exist, so a killed run leaves
/// nothing behind for long and a run that is still going is never touched.
private let testRunDirectory: URL? = {
    guard let root = try? sftpTestsRoot() else {
        return nil
    }
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
        guard name.hasPrefix("run-"), let owner = Int32(name.dropFirst(4)), owner != getpid() else {
            continue
        }
        if kill(owner, 0) != 0, errno == ESRCH {
            let url = root.appendingPathComponent(name)
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
    }
    return root.appendingPathComponent("run-\(getpid())", isDirectory: true)
}()

func withTemporaryDirectory(
    _ name: String, perform body: (URL) async throws -> Void
) async throws {
    guard let root = testRunDirectory else {
        throw NSError(domain: "TermosSFTPTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "No scratch root"])
    }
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
