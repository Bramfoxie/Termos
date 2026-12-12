import Foundation

/// Result of removeTree. Entries that failed are listed, the rest counted.
public struct SFTPRemoveSummary: Sendable, Equatable {
    public var removedFiles = 0
    public var removedDirectories = 0
    public var failed: [SFTPTransferEntry] = []

    public init() {}

    public var isComplete: Bool {
        failed.isEmpty
    }
}

extension SFTPClient {
    /// Removes a file, a link or a directory with everything below it. A link
    /// is removed itself and never followed. A failed entry is recorded and
    /// the others go on, so a directory that still holds a failed entry is
    /// reported as failed too.
    public func removeTree(
        _ path: some SFTPPathConvertible,
        maximumDepth: Int = 128
    ) async throws -> SFTPRemoveSummary {
        var summary = SFTPRemoveSummary()
        let root = Self.withoutTrailingSlash(path.sftpPath)
        let attributes = try await lstat(root)
        do {
            try await removeEntry(
                root, attributes: attributes, display: root.string, depth: 0, maximumDepth: max(1, maximumDepth),
                summary: &summary
            )
        } catch {
            guard !isFatalTransferError(error), let failure = error as? SFTPError else {
                throw error
            }
            summary.failed.append(SFTPTransferEntry(path: root.string, result: .failed(failure)))
        }
        return summary
    }

    private func removeEntry(
        _ path: SFTPPath,
        attributes: SFTPAttributes,
        display: String,
        depth: Int,
        maximumDepth: Int,
        summary: inout SFTPRemoveSummary
    ) async throws {
        if attributes.isDirectory {
            guard depth < maximumDepth else {
                throw SFTPError.directoryTooDeep(path: display)
            }
            let before = summary.failed.count
            let entries = try await uncheckedEntries(at: path)
            for entry in entries {
                let childDisplay = display + "/" + entry.name.string
                do {
                    guard entry.name.isSingleComponent else {
                        throw SFTPError.pathEscapesBase(path: childDisplay)
                    }
                    let child = path.appending(entry.name)
                    let childAttributes = entry.attributes.fileType == nil ? try await lstat(child) : entry.attributes
                    try await removeEntry(
                        child, attributes: childAttributes, display: childDisplay, depth: depth + 1,
                        maximumDepth: maximumDepth, summary: &summary
                    )
                } catch {
                    guard !isFatalTransferError(error), let failure = error as? SFTPError else {
                        throw error
                    }
                    summary.failed.append(SFTPTransferEntry(path: childDisplay, result: .failed(failure)))
                }
            }
            if summary.failed.count == before {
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
