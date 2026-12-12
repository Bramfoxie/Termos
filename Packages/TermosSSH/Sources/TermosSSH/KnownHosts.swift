import Foundation

enum KnownHostsStore {
    static func canonicalHost(host: String, port: Int) -> String {
        port == 22 ? host : "[\(host)]:\(port)"
    }

    static func withLock<T>(file: String, _ body: () async throws -> T) async throws -> T {
        let lockURL =
            URL(fileURLWithPath: (file as NSString).deletingLastPathComponent)
            .appendingPathComponent("kh.lock")
        try "lock\n".write(to: lockURL, atomically: true, encoding: .utf8)
        let handle = try FileHandle(forUpdating: lockURL)
        defer { try? handle.close() }
        try handle.lock(lockType: .exclusive)
        defer { try? handle.unlock() }
        return try await body()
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
        if result.exitCode == 0 {
            let text = String(data: result.stdout, encoding: .utf8) ?? ""
            return
                text
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        }
        if result.exitCode == 1,
            (String(data: result.stderr, encoding: .utf8) ?? "").trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        {
            return []
        }
        throw SSHError.unknown(
            text: "ssh-keygen -F failed: \(String(data: result.stderr, encoding: .utf8) ?? "")")
    }

    static func removeEntries(
        host: String,
        port: Int,
        file: String,
        keygenPath: String,
        environment: [String: String]
    ) async throws {
        guard FileManager.default.fileExists(atPath: file) else { return }
        let result = try await ProcessRunner.run(
            path: keygenPath,
            arguments: ["-R", canonicalHost(host: host, port: port), "-f", file],
            environment: environment,
            timeout: 15)
        try? FileManager.default.removeItem(atPath: file + ".old")
        if result.exitCode == 0 { return }
        let detail = String(data: result.stderr, encoding: .utf8) ?? ""
        if detail.contains("not found") { return }
        throw SSHError.unknown(text: "ssh-keygen -R failed: \(detail)")
    }

    static func commit(
        host: String,
        port: Int,
        lines: [String],
        file: String,
        keygenPath: String,
        environment: [String: String]
    ) async throws {
        try await withLock(file: file) {
            var kept: [String] = []
            if FileManager.default.fileExists(atPath: file) {
                let current = try await findEntries(
                    host: host, port: port, file: file, keygenPath: keygenPath,
                    environment: environment)
                kept =
                    (try? String(contentsOfFile: file, encoding: .utf8))?
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") && !current.contains($0) }
                    ?? []
            }
            let body = (kept + lines).joined(separator: "\n") + "\n"
            try Data(body.utf8).write(
                to: URL(fileURLWithPath: file), options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file)
            try? FileManager.default.removeItem(atPath: file + ".old")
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
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
        let result = try await ProcessRunner.run(
            path: keygenPath,
            arguments: [keygenPath, "-l", "-f", url.path],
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

private extension FileHandle {
    enum LockType {
        case shared
        case exclusive
    }

    func lock(lockType: LockType) throws {
        var operation: Int32 = LOCK_NB
        switch lockType {
        case .shared: operation |= LOCK_SH
        case .exclusive: operation |= LOCK_EX
        }
        let deadline = Date().addingTimeInterval(30)
        while flock(fileDescriptor, operation) != 0 {
            if errno != EWOULDBLOCK {
                throw SSHError.unknown(text: "known_hosts lock failed")
            }
            if Date() > deadline {
                throw SSHError.unknown(text: "known_hosts lock timed out")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    func unlock() throws {
        if flock(fileDescriptor, LOCK_UN) != 0 {
            throw SSHError.unknown(text: "known_hosts unlock failed")
        }
    }
}
