import Foundation

/// Result of removeTree. Entries that failed are listed, the rest counted.
/// At most retainedFailureLimit failures are kept in the list, and
/// failedCount has the total.
public struct SFTPRemoveSummary: Sendable, Equatable {
    public static let retainedFailureLimit = 1000

    public var removedFiles = 0
    public var removedDirectories = 0
    public var failed: [SFTPTransferEntry] = []
    public var failedCount = 0

    public init() {}

    public var isComplete: Bool {
        failedCount == 0
    }

    mutating func recordFailure(_ entry: SFTPTransferEntry) {
        failedCount += 1
        if failed.count < Self.retainedFailureLimit {
            failed.append(entry)
        }
    }
}

extension SFTPClient {
    /// Removes a file, a link or a directory with everything below it. A link
    /// is removed itself and never followed. A failed entry is recorded and
    /// the others go on, so a directory that still holds a failed entry is
    /// reported as failed too. Directories are listed one batch at a time
    /// and a listing of more than maximumEntriesPerDirectory entries fails
    /// the directory with directoryTooLarge.
    ///
    /// Before it lists a directory the call checks with LSTAT that the path
    /// is still a directory, and fails the entry with typeMismatch when it is
    /// not. SFTP version 3 has no request that opens a directory without
    /// following a link, so a path that is replaced by a link between that
    /// check and the listing is followed, and the contents of its target are
    /// removed. Use this only on a tree that nobody else can change.
    public func removeTree(
        _ path: some SFTPPathConvertible,
        maximumDepth: Int = 128,
        maximumEntriesPerDirectory: Int = 1_000_000
    ) async throws -> SFTPRemoveSummary {
        var summary = SFTPRemoveSummary()
        let root = Self.withoutTrailingSlash(path.sftpPath)
        let attributes = try await lstat(root)
        let limits = RemoveLimits(
            maximumDepth: max(1, maximumDepth), maximumEntries: max(1, maximumEntriesPerDirectory)
        )
        do {
            try await removeEntry(
                root, attributes: attributes, display: root.string, depth: 0, limits: limits,
                isVerified: true, summary: &summary
            )
        } catch {
            guard !isFatalTransferError(error), let failure = error as? SFTPError else {
                throw error
            }
            summary.recordFailure(SFTPTransferEntry(path: root.string, result: .failed(failure)))
        }
        return summary
    }

    private struct RemoveLimits {
        var maximumDepth: Int
        var maximumEntries: Int
    }

    private func removeEntry(
        _ path: SFTPPath,
        attributes: SFTPAttributes,
        display: String,
        depth: Int,
        limits: RemoveLimits,
        isVerified: Bool,
        summary: inout SFTPRemoveSummary
    ) async throws {
        if attributes.isDirectory {
            guard depth < limits.maximumDepth else {
                throw SFTPError.directoryTooDeep(path: display)
            }
            if !isVerified {
                guard try await lstat(path).isDirectory else {
                    throw SFTPError.typeMismatch(path: display)
                }
            }
            let before = summary.failedCount
            // The server may skip entries that are removed while it lists, so
            // a pass that removed something and failed nowhere is repeated.
            var again = true
            while again {
                let removedBefore = summary.removedFiles + summary.removedDirectories
                try await removeChildren(
                    of: path, display: display, depth: depth, limits: limits, summary: &summary
                )
                again = summary.removedFiles + summary.removedDirectories > removedBefore
                    && summary.failedCount == before
            }
            if summary.failedCount == before {
                try await removeDirectory(path)
                summary.removedDirectories += 1
            } else {
                throw SFTPError.serverStatus(code: .failure, message: "Directory not empty")
            }
        } else {
            try await remove(path)
            summary.removedFiles += 1
        }
    }

    private func removeChildren(
        of path: SFTPPath,
        display: String,
        depth: Int,
        limits: RemoveLimits,
        summary: inout SFTPRemoveSummary
    ) async throws {
        let reader = SFTPDirectoryReader(
            client: self, path: path, validatesNames: false, maximumEntries: limits.maximumEntries
        )
        do {
            while let batch = try await reader.nextBatch() {
                for entry in batch {
                    let childDisplay = display + "/" + entry.name.string
                    do {
                        guard entry.name.isSingleComponent else {
                            throw SFTPError.pathEscapesBase(path: childDisplay)
                        }
                        let child = path.appending(entry.name)
                        let childAttributes = entry.attributes.fileType == nil ? try await lstat(child) : entry.attributes
                        try await removeEntry(
                            child, attributes: childAttributes, display: childDisplay, depth: depth + 1,
                            limits: limits, isVerified: entry.attributes.fileType == nil, summary: &summary
                        )
                    } catch {
                        guard !isFatalTransferError(error), let failure = error as? SFTPError else {
                            throw error
                        }
                        summary.recordFailure(SFTPTransferEntry(path: childDisplay, result: .failed(failure)))
                    }
                }
            }
        } catch {
            await reader.close()
            throw error
        }
    }

    /// Runs body with a started client and closes the client and its
    /// channel on every path.
    public static func withClient<T: Sendable>(
        channel: SFTPChannel,
        configuration: SFTPClientConfiguration = SFTPClientConfiguration(),
        body: (SFTPClient) async throws -> T
    ) async throws -> T {
        let client = SFTPClient(channel: channel, configuration: configuration)
        do {
            try await client.start()
            let result = try await body(client)
            await client.close()
            await channel.close()
            return result
        } catch {
            await client.close()
            await channel.close()
            throw error
        }
    }
}
