import Darwin
import Foundation
import TermosSFTP
import TermosSSH

/// Lets TermosSFTP talk over the sftp subsystem of an SSH connection.
struct SubsystemSFTPChannel: SFTPChannel {
    let channel: any SSHSubsystemChannel

    func read() async throws -> Data? { try await channel.read() }
    func write(_ data: Data) async throws { try await channel.write(data) }
    func close() async { await channel.close() }
}

extension SSHConnection {
    /// Opens the sftp subsystem on this connection and starts a client on it.
    /// A client that fails to start is closed before the error is rethrown.
    func openSFTP(configuration: SFTPClientConfiguration = SFTPClientConfiguration()) async throws -> SFTPClient {
        let channel = try await openSubsystem("sftp")
        let client = SFTPClient(channel: SubsystemSFTPChannel(channel: channel), configuration: configuration)
        do {
            try await client.start()
        } catch {
            await client.close()
            throw error
        }
        return client
    }
}

/// What lstat says about a local path.
struct LocalInfo: Sendable {
    enum Kind: Sendable { case regular, directory, symlink, other }

    var kind: Kind
    var size: UInt64
    var modified: Date
    var mode: UInt32

    var transferInfo: TransferFileInfo {
        TransferFileInfo(size: kind == .directory ? nil : size, modified: modified, isDirectory: kind == .directory)
    }

    /// Nil when nothing is at the path. `follow` resolves a link at the last component.
    static func of(_ path: String, follow: Bool = false) -> LocalInfo? {
        switch read(path, follow: follow) {
        case .success(let info): return info
        case .failure: return nil
        }
    }

    enum StatResult {
        case success(LocalInfo)
        case failure(Int32)
    }

    /// The info of a path, or the errno of the failed stat. `follow` resolves a link
    /// at the last component.
    static func read(_ path: String, follow: Bool = false) -> StatResult {
        var info = stat()
        let result = follow ? stat(path, &info) : lstat(path, &info)
        guard result == 0 else { return .failure(errno) }
        let kind: Kind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .regular
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return .success(LocalInfo(
            kind: kind, size: UInt64(max(0, info.st_size)), modified: Date(timeIntervalSince1970: seconds),
            mode: UInt32(info.st_mode) & 0o7777))
    }
}

extension SFTPAttributes {
    var transferInfo: TransferFileInfo {
        TransferFileInfo(
            size: isDirectory ? nil : size, modified: modifiedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            isDirectory: isDirectory)
    }
}

enum TransferNames {
    /// "report 2.pdf" for n = 2. A leading dot does not start an extension, and the
    /// compressed tar extensions stay together.
    static func numbered(_ name: String, _ n: Int) -> String {
        let (base, ext) = split(name)
        return ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
    }

    static func split(_ name: String) -> (String, String) {
        let lower = name.lowercased()
        for compound in [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"] where lower.hasSuffix(compound) && lower.count > compound.count {
            let cut = name.index(name.endIndex, offsetBy: -compound.count)
            return (String(name[..<cut]), String(name[name.index(after: cut)...]))
        }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else {
            return (name, "")
        }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    static let maximumNumber = 10_000

    static func freeLocalName(in directory: String, for name: String) throws -> String {
        for n in 2...maximumNumber {
            let candidate = numbered(name, n)
            if LocalInfo.of(directory + "/" + candidate) == nil { return candidate }
        }
        throw SFTPError.conflict(path: directory + "/" + name)
    }

    static func freeRemoteName(in directory: SFTPPath, for name: String, client: SFTPClient) async throws -> String {
        for n in 2...maximumNumber {
            let candidate = numbered(name, n)
            if try await !client.exists(directory.appending(candidate)) { return candidate }
        }
        throw SFTPError.conflict(path: directory.appending(name).string)
    }

    /// The key two names share when an APFS volume would treat them as one file.
    static func folded(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }
}

/// Removes the resumable partial files TermosSFTP keeps next to an interrupted target.
///
/// A partial is named ".<name>.<digest>.sftp-resume" and has a record ending in ".meta"
/// that repeats the identity and source path; only partials whose record names this
/// transfer are removed.
enum PartialCleanup {
    private struct Record: Decodable {
        var identity: String
        var path: Data
    }

    static let suffix = Data(".sftp-resume".utf8)
    static let recordSuffix = Data(".sftp-resume.meta".utf8)

    /// The part of a staging name before the digest, as TermosSFTP builds it.
    static func prefix(for name: Data) -> Data {
        var head = Data(name.prefix(100))
        if head.count < name.count, String(data: name, encoding: .utf8) != nil {
            while !head.isEmpty, String(data: head, encoding: .utf8) == nil { head.removeLast() }
        }
        var result = Data([0x2E])
        result.append(head)
        result.append(0x2E)
        return result
    }

    static func matches(_ candidate: Data, prefix: Data) -> Bool {
        candidate.count == prefix.count + 32 + recordSuffix.count && candidate.starts(with: prefix)
            && candidate.suffix(recordSuffix.count) == recordSuffix
    }

    static func recordMatches(_ data: Data, identity: String, path: Data) -> Bool {
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else { return false }
        return record.identity == identity && record.path == path
    }

    /// False when the directory could not be read or a matching file stayed.
    @discardableResult
    static func removeLocal(_ reference: PartialReference, identity: String) -> Bool {
        guard case .local(let directory) = reference.side else { return true }
        let prefix = prefix(for: reference.name)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return !FileManager.default.fileExists(atPath: directory)
        }
        var removed = true
        for name in names {
            let bytes = Data(name.utf8)
            guard matches(bytes, prefix: prefix) else { continue }
            let recordPath = directory + "/" + name
            guard LocalInfo.of(recordPath)?.kind == .regular,
                let handle = FileHandle(forReadingAtPath: recordPath)
            else { continue }
            let data = (try? handle.read(upToCount: 65_536)) ?? nil
            try? handle.close()
            guard let data, recordMatches(data, identity: identity, path: reference.recordedPath) else { continue }
            let partial = String(name.dropLast(".meta".count))
            if LocalInfo.of(directory + "/" + partial).map({ $0.kind == .regular }) ?? true {
                if unlink(directory + "/" + partial) != 0, errno != ENOENT { removed = false }
            }
            if unlink(recordPath) != 0, errno != ENOENT { removed = false }
        }
        return removed
    }

    /// Returns the references whose files may still be there: the directory could not be
    /// listed or a removal failed. A missing directory counts as removed.
    static func removeRemote(_ references: [PartialReference], identity: String, client: SFTPClient) async -> [PartialReference] {
        var byDirectory: [SFTPPath: [PartialReference]] = [:]
        for reference in references {
            if case .remote(let directory) = reference.side { byDirectory[directory, default: []].append(reference) }
        }
        var left: [PartialReference] = []
        for (directory, group) in byDirectory {
            let entries: [SFTPEntry]
            do {
                entries = try await client.contentsOfDirectory(at: directory, limit: 2_000_000)
            } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
                continue
            } catch {
                left += group
                continue
            }
            for reference in group {
                let prefix = prefix(for: reference.name)
                var removed = true
                for entry in entries where matches(entry.name.bytes, prefix: prefix) && entry.attributes.isRegularFile {
                    let recordPath = directory.appending(entry.name)
                    guard let data = try? await readSmall(recordPath, client: client) else {
                        removed = false
                        continue
                    }
                    guard recordMatches(data, identity: identity, path: reference.recordedPath) else { continue }
                    let partial = SFTPPath(bytes: entry.name.bytes.dropLast(".meta".utf8.count))
                    if !(await removeIfPresent(directory.appending(partial), client: client)) { removed = false }
                    if !(await removeIfPresent(recordPath, client: client)) { removed = false }
                }
                if !removed { left.append(reference) }
            }
        }
        return left
    }

    private static func removeIfPresent(_ path: SFTPPath, client: SFTPClient) async -> Bool {
        do {
            try await client.remove(path)
            return true
        } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
            return true
        } catch {
            return false
        }
    }

    private static func readSmall(_ path: SFTPPath, client: SFTPClient) async throws -> Data {
        let handle = try await client.open(path, flags: [.read])
        defer { Task { try? await client.closeHandle(handle) } }
        return try await client.read(handle, offset: 0, length: 65_536)
    }
}
