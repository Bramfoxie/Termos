import CryptoKit
import Foundation

enum KnownHostsStore {
    static let failure = SSHError.unknown(text: "Invalid SSH trust store")

    static func normalized(_ host: String) -> String {
        let bare =
            host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var address = in6_addr()
        if inet_pton(AF_INET6, bare, &address) == 1 {
            var bytes = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if let pointer = inet_ntop(AF_INET6, &address, &bytes, socklen_t(bytes.count)) {
                return String(cString: pointer)
            }
        }
        return bare.lowercased()
    }

    static func canonicalHost(host: String, port: Int) -> String {
        let bare = normalized(host)
        return port == 22 ? bare : "[\(bare)]:\(port)"
    }

    static func withLock<T>(file: String, _ body: () throws -> T) async throws -> T {
        let path = file + ".lock"
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600, info.st_nlink == 1
        else { throw failure }
        let end = ContinuousClock.now + .seconds(30)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < end else { throw failure }
            try await Task.sleep(for: .milliseconds(10))
        }
        var current = stat()
        guard lstat(path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino
        else { throw failure }
        try Task.checkCancellation()
        return try body()
    }

    static func readStore(_ file: String) throws -> [String] {
        let fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return [] }
            throw failure
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1,
            let data = try? (FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()),
            let text = String(data: data, encoding: .utf8), !text.utf8.contains(0)
        else { throw failure }
        let lines = text.split(separator: "\n").map(String.init)
        for line in lines where !line.hasPrefix("#") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 3, !fields[0].contains(","), !fields[0].hasPrefix("@"),
                Data(base64Encoded: String(fields[2])) != nil
            else { throw failure }
        }
        return lines
    }

    static func matches(_ line: String, host: String) throws -> Bool {
        guard !line.hasPrefix("#"), let name = line.split(whereSeparator: { $0.isWhitespace }).first
        else { return false }
        if !name.hasPrefix("|") { return name.lowercased() == host }
        let parts = name.split(separator: "|")
        guard parts.count == 3, parts[0] == "1", let salt = Data(base64Encoded: String(parts[1])),
            let digest = Data(base64Encoded: String(parts[2])), salt.count == 20, digest.count == 20
        else { throw failure }
        return HMAC<Insecure.SHA1>.isValidAuthenticationCode(
            digest, authenticating: Data(host.utf8), using: SymmetricKey(data: salt))
    }

    struct Update: Sendable {
        let host: String
        let previous: [String]
        let candidate: String
    }

    static func publish(_ updates: [Update], file: String) async throws {
        try await withLock(file: file) {
            var lines = try readStore(file)
            for update in updates {
                let current = try lines.filter { try matches($0, host: update.host) }
                if current == [update.candidate] { continue }
                guard current == update.previous else { throw failure }
                lines.removeAll { current.contains($0) }
                lines.append(update.candidate)
            }
            let tmp = file + "." + UUID().uuidString
            let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw failure }
            defer {
                close(fd)
                unlink(tmp)
            }
            let bytes = Data((lines.joined(separator: "\n") + "\n").utf8)
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: bytes)
            try Task.checkCancellation()
            guard rename(tmp, file) == 0 else { throw failure }
        }
    }

    static func fingerprint(_ key: String, keygen: String, env: [String: String]) async throws -> (
        String, String
    ) {
        let result = try await ProcessRunner.run(
            path: keygen, arguments: ["-l", "-f", "-"],
            environment: env, stdin: Data((key + "\n").utf8))
        let parts = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: {
            $0.isWhitespace
        })
        guard result.exitCode == 0, parts.count >= 4, parts[1].hasPrefix("SHA256:") else {
            throw failure
        }
        return (String(parts.last!.dropFirst().dropLast()), String(parts[1]))
    }
}
