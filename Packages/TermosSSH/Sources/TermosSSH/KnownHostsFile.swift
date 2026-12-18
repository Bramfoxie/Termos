import CryptoKit
import Foundation

/// The file format and locking of the app-owned trust store. Each line is
/// `host algorithm base64-key`, where host is the canonical `name` or
/// `[name]:port`, or the OpenSSH hashed form `|1|salt|digest` of it. It is
/// not a general OpenSSH known_hosts file: comments, markers, patterns, host
/// lists, duplicate pins and trailing fields make the whole file unusable.
public enum KnownHostsFile {
    public static let byteLimit = 8 * 1024 * 1024

    public enum Failure: Error, Sendable, Equatable {
        /// The file or its lock cannot be used safely, or does not parse.
        case unusable
        case tooLarge
    }

    public struct Entry: Sendable {
        /// The line as it is stored, without the newline.
        public let line: String
        /// The host field, cleartext or hashed.
        public let host: String
        public let algorithm: String
        public let key: Data
    }

    /// The cleartext host field for a name in canonical form.
    public static func hostField(name: String, port: Int) -> String {
        port == 22 ? name : "[\(name)]:\(port)"
    }

    public static func isHostField(_ field: String) -> Bool {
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
            && hostField(name: KnownHostsStore.normalized(host), port: port) == field
    }

    /// Whether `key` is a public key blob of the named algorithm.
    public static func isKey(algorithm: String, key: Data) -> Bool {
        let name = algorithm.utf8
        return (1...128).contains(name.count) && name.allSatisfy { (33...126).contains($0) && $0 != 44 }
            && key.count <= 65_536 && key.count > 4 + name.count
            && key.prefix(4).reduce(0, { ($0 << 8) | Int($1) }) == name.count
            && key.dropFirst(4).starts(with: name)
    }

    /// The names a host field stands for, out of `names` in the form of `hostField`.
    public static func names<Value>(matching field: String, in names: [String: Value]) throws(Failure) -> [String] {
        guard field.hasPrefix("|") else { return names[field] == nil ? [] : [field] }
        guard let (salt, digest) = hash(field) else { throw .unusable }
        let secret = SymmetricKey(data: salt)
        return names.keys.filter {
            HMAC<Insecure.SHA1>.isValidAuthenticationCode(digest, authenticating: Data($0.utf8), using: secret)
        }
    }

    /// `bytes` is nil when there is no file.
    public static func read(_ file: String) throws(Failure) -> (entries: [Entry], bytes: Data?) {
        let fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return ([], nil) }
            throw .unusable
        }
        defer { close(fd) }
        let info = try ownedFile(fd)
        guard info.st_size <= byteLimit else { throw .tooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(fd, &buffer, min(buffer.count, byteLimit - data.count + 1))
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw .unusable }
            guard count <= byteLimit - data.count else { throw .tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { throw .unusable }
        var entries: [Entry] = []
        var pins = Set<String>()
        for line in text.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 3, isHostField(String(fields[0])),
                let key = Data(base64Encoded: String(fields[2])), isKey(algorithm: String(fields[1]), key: key),
                pins.insert(fields[0] + " " + fields[1]).inserted
            else { throw .unusable }
            entries.append(Entry(line: String(line), host: String(fields[0]), algorithm: String(fields[1]), key: key))
        }
        return (entries, data)
    }

    /// Writes a private temporary file beside `file`, to be renamed over it.
    public static func stage(_ bytes: Data, for file: String) throws(Failure) -> String {
        let path = file + "." + UUID().uuidString
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .unusable }
        defer { close(fd) }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: bytes)
        } catch {
            unlink(path)
            throw .unusable
        }
        return path
    }

    /// The lock file beside the trust store. Every writer holds it.
    public struct Lock {
        private let path: String
        private let descriptor: Int32
        private let info: stat

        /// Opens the lock file without taking the lock. Call `close` on every path.
        public init(for file: String) throws(Failure) {
            path = file + ".lock"
            descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw .unusable }
            do {
                info = try KnownHostsFile.ownedFile(descriptor)
                guard info.st_mode & 0o7777 == 0o600 else { throw Failure.unusable }
            } catch {
                Darwin.close(descriptor)
                throw .unusable
            }
        }

        /// False while somebody else holds the lock.
        public func tryAcquire() throws(Failure) -> Bool {
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                guard errno == EWOULDBLOCK else { throw .unusable }
                return false
            }
            var current = stat()
            guard lstat(path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino
            else { throw .unusable }
            return true
        }

        /// Releases the lock.
        public func close() {
            Darwin.close(descriptor)
        }
    }

    private static func ownedFile(_ fd: Int32) throws(Failure) -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1
        else { throw .unusable }
        return info
    }

    private static func hash(_ field: String) -> (salt: Data, digest: Data)? {
        let parts = field.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "1",
            let salt = Data(base64Encoded: String(parts[2])),
            let digest = Data(base64Encoded: String(parts[3])), salt.count == 20, digest.count == 20
        else { return nil }
        return (salt, digest)
    }
}
