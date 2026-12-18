import CryptoKit
import Foundation

/// What a partial file belongs to. The staging name comes from a digest of
/// the key and a small record next to the file repeats it, so a file with
/// that name but no matching record is somebody else's and is left alone.
struct ResumeKey: Codable, Equatable, Sendable {
    var identity: String
    var path: Data
    var size: UInt64
    var modified: UInt32
    /// Upload only: device and inode of the local source.
    var local: String?

    /// The part of a partial that is compared with the source before it is
    /// continued.
    static let verifiedTail: UInt64 = 1 << 20
    static let maximumRecordSize = 64 * 1024
    private static let suffix = "sftp-resume"
    private static let recordSuffix = Data(".meta".utf8)

    var digest: String {
        var input = Data()
        func put(_ bytes: Data) {
            input.append(contentsOf: withUnsafeBytes(of: UInt64(bytes.count).bigEndian, Array.init))
            input.append(bytes)
        }
        put(Data(identity.utf8))
        put(path)
        put(Data(withUnsafeBytes(of: size.bigEndian, Array.init)))
        put(Data(withUnsafeBytes(of: modified.bigEndian, Array.init)))
        put(Data((local ?? "").utf8))
        return SHA256.hash(data: input).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func stagingName(for name: Data) -> Data {
        PartialName.make(for: name, identifier: digest, suffix: Self.suffix)
    }

    static func recordName(for staging: Data) -> Data {
        staging + recordSuffix
    }

    static func stagingName(ofRecord record: Data) -> Data {
        Data(record.dropLast(recordSuffix.count))
    }

    /// Whether `candidate` has the form of a record beside a partial of the target `name`.
    static func isRecordName(_ candidate: Data, of name: Data) -> Bool {
        let digestLength = 32
        let form = recordName(
            for: PartialName.make(for: name, identifier: String(repeating: "0", count: digestLength), suffix: suffix)
        )
        let tail = suffix.utf8.count + 1 + recordSuffix.count
        let head = form.count - tail - digestLength
        return candidate.count == form.count && candidate.prefix(head) == form.prefix(head)
            && candidate.suffix(tail) == form.suffix(tail)
    }

    /// Whether the record found under `recordName` was written for this target and identity.
    static func names(_ record: Data, recordName: Data, of target: SFTPPartialTarget, identity: String) -> Bool {
        guard record.count <= maximumRecordSize,
            let key = try? JSONDecoder().decode(ResumeKey.self, from: record)
        else { return false }
        return key.identity == identity && key.path == target.remotePath.bytes
            && self.recordName(for: key.stagingName(for: target.name)) == recordName
    }

    func record() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let record = try encoder.encode(self)
        guard record.count <= Self.maximumRecordSize else {
            throw SFTPError.requestTooLarge(length: record.count)
        }
        return record
    }

    func matches(_ record: Data) -> Bool {
        record.count <= Self.maximumRecordSize
            && (try? JSONDecoder().decode(ResumeKey.self, from: record)) == self
    }
}

extension SFTPTransferOptions {
    func requireResumeIdentity() throws -> String? {
        guard conflict == .resume else {
            return nil
        }
        guard let resumeIdentity, !resumeIdentity.isEmpty else {
            throw SFTPError.resumeIdentityRequired
        }
        return resumeIdentity
    }
}

/// Partial uploads this process is continuing. SFTP has no file lock, so
/// this only keeps two transfers of one client from sharing a partial.
final class ResumeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var held = Set<Data>()

    func claim(_ key: Data) -> Bool {
        lock.withLock { held.insert(key).inserted }
    }

    func release(_ key: Data) {
        lock.withLock { _ = held.remove(key) }
    }
}
