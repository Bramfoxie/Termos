import Foundation

/// The pins of `KnownHostsFile` as the transport uses them: one exact pin per
/// endpoint and key algorithm.
enum KnownHostsStore {
    static let failure = SSHError.invalidTrustStore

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
        KnownHostsFile.hostField(name: normalized(host), port: port)
    }

    static func withLock<T>(file: String, _ body: () async throws -> T) async throws -> T {
        let lock: KnownHostsFile.Lock
        do { lock = try KnownHostsFile.Lock(for: file) } catch { throw failure }
        defer { lock.close() }
        let end = ContinuousClock.now + .seconds(30)
        while true {
            let held: Bool
            do { held = try lock.tryAcquire() } catch { throw failure }
            if held { break }
            guard ContinuousClock.now < end else { throw failure }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        return try await body()
    }

    static func readStore(_ file: String) throws -> [String] {
        do { return try KnownHostsFile.read(file).entries.map(\.line) } catch { throw failure }
    }

    static func fields(_ line: String) -> [Substring] {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" })
    }

    static func matches(_ line: String, host: String) throws -> Bool {
        guard let field = fields(line).first else { return false }
        do { return try !KnownHostsFile.names(matching: String(field), in: [host: ()]).isEmpty } catch { throw failure }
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
        var remaining = KnownHostsFile.byteLimit
        for line in lines {
            guard line.utf8.count < remaining else { throw failure }
            remaining -= line.utf8.count + 1
        }
        let tmp: String
        do { tmp = try KnownHostsFile.stage(Data((lines.joined(separator: "\n") + "\n").utf8), for: file) } catch {
            throw failure
        }
        defer { unlink(tmp) }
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
