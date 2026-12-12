import Foundation

enum KnownHostsStore {
    static func canonicalHost(host: String, port: Int) -> String {
        port == 22 ? host : "[\(host)]:\(port)"
    }

    static func findEntries(
        host: String,
        port: Int,
        file: String,
        keygenPath: String,
        environment: [String: String]
    ) async throws -> [String] {
        guard FileManager.default.fileExists(atPath: file) else { return [] }
        let result = try await ProcessRunner.run(
            path: keygenPath,
            arguments: ["-F", canonicalHost(host: host, port: port), "-f", file],
            environment: environment,
            timeout: 15)
        guard result.exitCode == 0 else { return [] }
        let text = String(data: result.stdout, encoding: .utf8) ?? ""
        return
            text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    static func removeEntries(
        host: String,
        port: Int,
        file: String,
        keygenPath: String,
        environment: [String: String]
    ) async throws {
        guard FileManager.default.fileExists(atPath: file) else { return }
        _ = try await ProcessRunner.run(
            path: keygenPath,
            arguments: ["-R", canonicalHost(host: host, port: port), "-f", file],
            environment: environment,
            timeout: 15)
        try? FileManager.default.removeItem(atPath: file + ".old")
    }

    static func appendEntry(line: String, file: String) throws {
        let entry = line.hasSuffix("\n") ? line : line + "\n"
        guard let data = entry.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: file) {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: URL(fileURLWithPath: file), options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file)
        }
    }

    static func fingerprint(
        entryLine: String,
        keygenPath: String,
        environment: [String: String]
    ) async throws -> (keyType: String, fingerprint: String)? {
        let url =
            FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((entryLine + "\n").utf8).write(to: url, options: [.atomic])
        let result = try await ProcessRunner.run(
            path: keygenPath,
            arguments: ["-l", "-f", url.path],
            environment: environment,
            timeout: 15)
        guard result.exitCode == 0 else { return nil }
        let text = (String(data: result.stdout, encoding: .utf8) ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        let parts = text.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard parts.count >= 4 else { return nil }
        let fingerprint = parts[1]
        var keyType = parts[3]
        if keyType.hasPrefix("("), keyType.hasSuffix(")") {
            keyType = String(keyType.dropFirst().dropLast())
        }
        guard fingerprint.hasPrefix("SHA256:") || fingerprint.hasPrefix("MD5:") else {
            return nil
        }
        return (keyType, fingerprint)
    }
}
