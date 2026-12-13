import CryptoKit
import Foundation

/// The app-owned trust store: one exact pin per endpoint and key algorithm,
/// written only by this package. Each line is `host algorithm base64-key`,
/// where host is the canonical `name` or `[name]:port`, or the OpenSSH hashed
/// form `|1|salt|digest` of it. The file is not a general OpenSSH known_hosts
/// file: comments, markers, patterns, host lists, duplicate pins and trailing
/// fields make readStore throw SSHError.invalidTrustStore.
enum KnownHostsStore {
    static let failure = SSHError.invalidTrustStore
    static let byteLimit = 8 * 1024 * 1024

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

    static func withLock<T>(file: String, _ body: () async throws -> T) async throws -> T {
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
        return try await body()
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
            info.st_uid == geteuid(), info.st_nlink == 1, info.st_size <= byteLimit
        else { throw failure }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, min(buffer.count, byteLimit - data.count + 1))
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= byteLimit - data.count else { throw failure }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { throw failure }
        let lines = text.split(separator: "\n").map(String.init)
        var pins = Set<String>()
        for line in lines {
            let fields = fields(line)
            guard fields.count == 3, validHostField(String(fields[0])),
                let blob = Data(base64Encoded: String(fields[2])), blob.count >= 4,
                blob.prefix(4).reduce(0, { ($0 << 8) | Int($1) }) == fields[1].utf8.count,
                blob.dropFirst(4).starts(with: fields[1].utf8),
                blob.count > 4 + fields[1].utf8.count,
                pins.insert(fields[0] + " " + fields[1]).inserted
            else { throw failure }
        }
        return lines
    }

    static func fields(_ line: String) -> [Substring] {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" })
    }

    private static func validHostField(_ field: String) -> Bool {
        if field.hasPrefix("|") { return hash(field) != nil }
        var host = field
        var port = 22
        if field.hasPrefix("["), let bracket = field.lastIndex(of: "]"),
            let addressPort = Int(field[field.index(after: bracket)...].dropFirst()),
            field[field.index(after: bracket)...].hasPrefix(":"),
            (1...65535).contains(addressPort)
        {
            port = addressPort
            host = String(field[field.index(after: field.startIndex)..<bracket])
        }
        return (try? SSHInputValidation.validateHost(host)) != nil
            && canonicalHost(host: host, port: port) == field
    }

    private static func hash(_ field: String) -> (Data, Data)? {
        let parts = field.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "1",
            let salt = Data(base64Encoded: String(parts[2])),
            let digest = Data(base64Encoded: String(parts[3])), salt.count == 20, digest.count == 20
        else { return nil }
        return (salt, digest)
    }

    static func matches(_ line: String, host: String) throws -> Bool {
        guard let name = fields(line).first else { return false }
        if !name.hasPrefix("|") { return name.lowercased() == host }
        guard let (salt, digest) = hash(String(name)) else { throw failure }
        return HMAC<Insecure.SHA1>.isValidAuthenticationCode(
            digest, authenticating: Data(host.utf8), using: SymmetricKey(data: salt))
    }

    struct Update: Sendable {
        let host: String
        let previous: [String]
        let candidate: String
    }

    static func authorize<T>(_ update: Update, file: String, _ body: () async throws -> T) async throws -> T {
        try await withLock(file: file) {
            let current = try pins(for: update, in: readStore(file))
            guard current == [update.candidate] || (current == update.previous && current.count <= 1)
            else { throw SSHError.trustChangedDuringConnect }
            return try await body()
        }
    }

    private static func pins(for update: Update, in lines: [String]) throws -> [String] {
        let algorithm = fields(update.candidate)[1]
        return try lines.filter {
            try matches($0, host: update.host) && fields($0)[1] == algorithm
        }
    }

    /// Revalidates every pin a route used and installs the changed ones under
    /// the store lock. `accepted` runs under the same lock once all pins still
    /// hold, so a concurrent replacement either precedes the check and fails
    /// it with trustChangedDuringConnect, or follows the acceptance and leaves
    /// the established connection running.
    static func publish(_ updates: [Update], file: String, accepted: () -> Void = {}) async throws {
        try await withLock(file: file) {
            var lines = try readStore(file)
            var changed = false
            for update in updates {
                let current = try pins(for: update, in: lines)
                if current == [update.candidate] { continue }
                guard current == update.previous, current.count <= 1 else {
                    throw SSHError.trustChangedDuringConnect
                }
                lines.removeAll { current.contains($0) }
                lines.append(update.candidate)
                changed = true
            }
            if changed { try install(lines, file: file) }
            accepted()
        }
    }

    static func install(_ lines: [String], file: String) throws {
        var remaining = byteLimit
        for line in lines {
            guard line.utf8.count < remaining else { throw failure }
            remaining -= line.utf8.count + 1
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

    static func fingerprint(
        _ key: String, keygen: String, env: [String: String], supervision: ChildSupervision
    ) async throws -> (String, String) {
        let result = try await ProcessRunner.run(
            path: keygen, arguments: ["-l", "-f", "-"],
            environment: env, stdin: Data((key + "\n").utf8), timeout: 10, supervision: supervision)
        let parts = String(decoding: result.stdout, as: UTF8.self).split(whereSeparator: {
            $0.isWhitespace
        })
        guard result.exitCode == 0, parts.count >= 4, parts[1].hasPrefix("SHA256:") else {
            throw SSHError.unknown(text: "Cannot read host key")
        }
        return (String(parts.last!.dropFirst().dropLast()), String(parts[1]))
    }
}
