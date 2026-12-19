import Darwin
import Foundation

public struct SFTPLocalEntry: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case file
        case directory
        case symbolicLink
        case other
    }

    public var kind: Kind
    public var size: UInt64
    public var modified: Date
    /// Without the file type bits.
    public var permissions: UInt32
}

/// A local directory held open, for walking a tree that may change meanwhile. Every name is
/// resolved below the directory itself and a link with that name is not followed, so putting
/// a link in place of the directory or of one of its parents cannot redirect an operation.
public struct SFTPLocalDirectory: Sendable {
    let base: LocalDirectory

    /// Follows links in `path`.
    public init(path: String) throws {
        base = try LocalDirectory.open(path: path)
    }

    private init(base: LocalDirectory) {
        self.base = base
    }

    /// The path the directory was opened by. It can lead elsewhere by now.
    public var path: String { base.path }

    public func identity() throws -> SFTPLocalDirectoryIdentity {
        let info = try base.stat()
        return SFTPLocalDirectoryIdentity(device: info.device, inode: info.inode)
    }

    public func directory(_ name: String) throws -> SFTPLocalDirectory {
        SFTPLocalDirectory(base: try base.openDirectory(Data(name.utf8)))
    }

    /// Without "." and "..", in the order the volume lists them.
    public func names() throws -> [String] {
        let reader = try base.nameReader()
        defer { reader.close() }
        var names: [String] = []
        while let batch = try reader.nextBatch(limit: 1024) {
            names += batch.map { String(decoding: $0, as: UTF8.self) }
        }
        return names
    }

    /// Nil when the name does not exist.
    public func entry(_ name: String) throws -> SFTPLocalEntry? {
        guard let info = try base.stat(Data(name.utf8)) else { return nil }
        let kind: SFTPLocalEntry.Kind =
            info.isRegularFile ? .file : info.isDirectory ? .directory : info.isSymbolicLink ? .symbolicLink : .other
        return SFTPLocalEntry(
            kind: kind, size: info.size, modified: Date(timeIntervalSince1970: TimeInterval(info.modifiedAt)),
            permissions: info.mode & 0o7777
        )
    }

    public func makeDirectory(_ name: String, permissions: UInt32) throws {
        try base.makeDirectory(Data(name.utf8), mode: permissions)
    }

    public func linkTarget(_ name: String) throws -> String {
        String(decoding: try base.readLink(Data(name.utf8)), as: UTF8.self)
    }

    public func makeLink(_ name: String, to target: String) throws {
        try base.makeSymlink(Data(name.utf8), target: Data(target.utf8))
    }

    public func removeFile(_ name: String) throws {
        try base.unlink(Data(name.utf8))
    }
}

extension SFTPClient {
    /// Uploads one regular file of `directory`, like `upload(localURL:)`, except that a link
    /// with that name fails with unsupportedFileType instead of being followed.
    @discardableResult
    public func upload(
        _ name: String,
        in directory: SFTPLocalDirectory,
        to remotePath: some SFTPPathConvertible,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil
    ) async throws -> SFTPTransferOutcome {
        let tracker = TransferTracker(progress: progress)
        defer { tracker.finish() }
        let outcome = try await uploadFile(
            from: directory.base, name: Data(name.utf8), followLinks: false, to: remotePath.sftpPath,
            display: name, options: options, tracker: tracker
        )
        tracker.fileFinished()
        tracker.finishDiscovery()
        return outcome
    }
}
