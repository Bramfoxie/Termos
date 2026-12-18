import CryptoKit
import Darwin
import Foundation
import TermosStore

public struct OpenSSHBackupHostKeyStore: BackupHostKeyStore {
    private static let byteLimit = 8 * 1_024 * 1_024
    private let file: String

    public nonisolated init(stateDirectory: URL) {
        file = stateDirectory.appendingPathComponent("kh").path
    }

    public func keys(for endpoints: Set<BackupEndpoint>) throws -> [BackupHostKey] {
        let names = Dictionary(grouping: endpoints, by: Self.name)
        let lines = try read().lines
        var keys: [BackupHostKey] = []
        for line in lines {
            let matches = try line.matchingNames(in: names)
            for name in matches {
                for endpoint in names[name, default: []] {
                    keys.append(BackupHostKey(endpoint: endpoint, algorithm: line.algorithm, blob: line.blob))
                }
            }
        }
        return keys
    }

    public func restore(_ keys: [BackupHostKey], mode: BackupApplyMode, commit: () throws -> Void) throws {
        let lock = file + ".lock"
        let fd = open(lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BackupError.hostKeyStoreUnavailable }
        defer { close(fd) }
        let info = try fileInfo(fd)
        var current = stat()
        guard info.st_mode & 0o7777 == 0o600, flock(fd, LOCK_EX | LOCK_NB) == 0,
              lstat(lock, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
            throw BackupError.hostKeyStoreUnavailable
        }

        let original = try read()
        let incoming = Dictionary(grouping: keys, by: \.algorithm).mapValues { keys in
            Dictionary(grouping: keys, by: { Self.name($0.endpoint) })
        }
        var retained: [String] = []
        var existing: [String: Set<String>] = [:]
        for line in original.lines {
            let matches = try line.matchingNames(in: incoming[line.algorithm, default: [:]])
            if matches.isEmpty || mode == .addMissing { retained.append(line.text) }
            for name in matches { existing[line.algorithm, default: []].insert(name) }
        }
        for key in keys {
            let name = Self.name(key.endpoint)
            guard key.isValid, Self.isHostField(name), !name.hasPrefix("|") else { throw BackupError.invalidContents }
            if mode == .addMissing, existing[key.algorithm]?.contains(name) == true { continue }
            retained.append("\(name) \(key.algorithm) \(key.blob.base64EncodedString())")
        }
        let updated = retained.joined(separator: "\n") + "\n"
        let bytes = Data(updated.utf8)
        guard bytes.count <= Self.byteLimit else { throw BackupError.sizeLimit }
        guard bytes != original.bytes else { return try commit() }
        try Task.checkCancellation()
        let stage = try stage(bytes)
        var removeStage = true
        defer { if removeStage { unlink(stage) } }
        if original.bytes == nil {
            guard rename(stage, file) == 0 else { throw BackupError.hostKeyStoreUnavailable }
        } else {
            guard renameatx_np(AT_FDCWD, stage, AT_FDCWD, file, UInt32(RENAME_SWAP)) == 0 else {
                throw BackupError.hostKeyStoreUnavailable
            }
        }
        do {
            try commit()
        } catch {
            let status = original.bytes == nil ? unlink(file) : rename(stage, file)
            guard status == 0 else {
                removeStage = false
                throw BackupError.hostKeyRollbackFailed
            }
            throw error
        }
    }

    private func read() throws -> (lines: [Line], bytes: Data?) {
        let fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return ([], nil) }
            throw BackupError.hostKeyStoreUnavailable
        }
        defer { close(fd) }
        let info = try fileInfo(fd)
        guard info.st_size <= Self.byteLimit else { throw BackupError.sizeLimit }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let requested = min(buffer.count, Self.byteLimit - data.count + 1)
            let count = Darwin.read(fd, &buffer, requested)
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw BackupError.hostKeyStoreUnavailable }
            guard count <= Self.byteLimit - data.count else { throw BackupError.sizeLimit }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else {
            throw BackupError.hostKeyStoreUnavailable
        }
        var seen: [String: Set<String>] = [:]
        let lines = try text.split(separator: "\n").map { text in
            let line = try Line(String(text))
            guard seen[line.field, default: []].insert(line.algorithm).inserted else {
                throw BackupError.hostKeyStoreUnavailable
            }
            return line
        }
        return (lines, data)
    }

    private func fileInfo(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw BackupError.hostKeyStoreUnavailable
        }
        return info
    }

    private func stage(_ bytes: Data) throws -> String {
        let path = file + "." + UUID().uuidString
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BackupError.hostKeyStoreUnavailable }
        defer { close(fd) }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: bytes)
        } catch {
            unlink(path)
            throw BackupError.hostKeyStoreUnavailable
        }
        return path
    }

    private static func name(_ endpoint: BackupEndpoint) -> String {
        endpoint.port == 22 ? endpoint.hostname : "[\(endpoint.hostname)]:\(endpoint.port)"
    }

    private nonisolated static func isHostField(_ field: String) -> Bool {
        if field.hasPrefix("|") { return Line.hash(field) != nil }
        if field.hasPrefix("["), let bracket = field.lastIndex(of: "]") {
            let suffix = field[field.index(after: bracket)...]
            guard suffix.hasPrefix(":"), let port = Int(suffix.dropFirst()), (1...65_535).contains(port),
                  port != 22, suffix.dropFirst() == String(port) else { return false }
            let host = String(field[field.index(after: field.startIndex)..<bracket])
            return isCanonicalHost(host)
        }
        return isCanonicalHost(field)
    }

    private nonisolated static func isCanonicalHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253, host.first != "-" else { return false }
        if host.contains(":") {
            return !host.contains("%") && (try? StoreValidation.hostname(host)) == host
        }
        return host.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95, 126].contains($0) }
    }

    private struct Line {
        let text: String
        let field: String
        let algorithm: String
        let blob: Data

        init(_ text: String) throws {
            let fields = text.split { $0 == " " || $0 == "\t" }
            guard fields.count == 3, let blob = Data(base64Encoded: String(fields[2])) else {
                throw BackupError.hostKeyStoreUnavailable
            }
            let field = String(fields[0])
            let algorithm = String(fields[1])
            let key = BackupHostKey(endpoint: .init(hostname: "", port: 22), algorithm: algorithm, blob: blob)
            guard key.isValid, OpenSSHBackupHostKeyStore.isHostField(field) else {
                throw BackupError.hostKeyStoreUnavailable
            }
            self.text = text
            self.field = field
            self.algorithm = algorithm
            self.blob = blob
        }

        func matchingNames<Value>(in names: [String: Value]) throws -> [String] {
            guard field.hasPrefix("|") else { return names[field] == nil ? [] : [field] }
            guard let (salt, digest) = Self.hash(field) else { throw BackupError.hostKeyStoreUnavailable }
            let key = SymmetricKey(data: salt)
            return names.keys.filter {
                HMAC<Insecure.SHA1>.isValidAuthenticationCode(digest, authenticating: Data($0.utf8), using: key)
            }
        }

        static func hash(_ field: String) -> (salt: Data, digest: Data)? {
            let parts = field.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0].isEmpty, parts[1] == "1",
                  let salt = Data(base64Encoded: String(parts[2])), salt.count == 20,
                  let digest = Data(base64Encoded: String(parts[3])), digest.count == 20 else { return nil }
            return (salt, digest)
        }
    }
}
