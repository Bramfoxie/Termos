import Foundation

/// Reads a remote directory one server batch at a time, so memory stays at
/// one batch however large the directory is. The handle closes when the
/// listing ends, fails, is cancelled, is closed, or the reader is released.
public actor SFTPDirectoryReader {
    private let client: SFTPClient
    private let path: SFTPPath
    private var handle: SFTPHandle?
    private let validatesNames: Bool
    private let maximumEntries: Int?
    private var received = 0
    private var emptyBatches = 0
    private var finished = false
    private var reading = false

    /// Batches in a row without an entry that end a listing as endless.
    private static let emptyBatchLimit = 64

    /// With maximumEntries set, a listing that returns more entries than that,
    /// dot entries included, fails with directoryTooLarge.
    init(client: SFTPClient, path: SFTPPath, validatesNames: Bool = true, maximumEntries: Int? = nil) {
        self.client = client
        self.path = path
        self.validatesNames = validatesNames
        self.maximumEntries = maximumEntries
    }

    deinit {
        if let handle, !finished {
            let client = client
            Task.detached {
                await client.closeQuietly(handle)
            }
        }
    }

    /// The next batch of entries without "." and "..", or nil at the end.
    /// Throws pathEscapesBase for a name with a slash or NUL, or an empty one.
    public func nextBatch() async throws -> [SFTPEntry]? {
        guard !reading else { throw SFTPError.unexpectedResponse }
        reading = true
        defer { reading = false }
        while !finished {
            do {
                let current: SFTPHandle
                if let handle {
                    current = handle
                } else {
                    current = try await client.openDirectory(path)
                    guard !finished else {
                        await client.closeQuietly(current)
                        return nil
                    }
                    handle = current
                }
                let reply = try await client.readDirectory(current)
                guard !finished else { return nil }
                guard let entries = reply else {
                    await close()
                    return nil
                }
                received += entries.count
                emptyBatches = entries.isEmpty ? emptyBatches + 1 : 0
                if let maximumEntries, received > maximumEntries {
                    throw SFTPError.directoryTooLarge(path: path.string)
                }
                if emptyBatches > Self.emptyBatchLimit {
                    throw SFTPError.directoryTooLarge(path: path.string)
                }
                var kept: [SFTPEntry] = []
                kept.reserveCapacity(entries.count)
                for entry in entries {
                    if entry.name.bytes == Data([0x2E]) || entry.name.bytes == Data([0x2E, 0x2E]) {
                        continue
                    }
                    guard !validatesNames || entry.name.isSingleComponent else {
                        throw SFTPError.pathEscapesBase(path: path.appending(entry.name).string)
                    }
                    kept.append(entry)
                }
                if !kept.isEmpty {
                    return kept
                }
            } catch {
                if finished { return nil }
                await close()
                throw error
            }
        }
        return nil
    }

    /// Closes the handle. Safe to call more than once and after the end.
    public func close() async {
        finished = true
        if let handle {
            self.handle = nil
            await client.closeQuietly(handle)
        }
    }
}

/// Entries of a remote directory in server order. Leaving the loop early,
/// by break or by cancellation, closes the remote handle.
public struct SFTPDirectoryListing: AsyncSequence, Sendable {
    public typealias Element = SFTPEntry

    let client: SFTPClient
    let path: SFTPPath

    public func makeAsyncIterator() -> Iterator {
        Iterator(reader: SFTPDirectoryReader(client: client, path: path))
    }

    public actor Iterator: AsyncIteratorProtocol {
        private let reader: SFTPDirectoryReader
        private var batch: [SFTPEntry] = []
        private var index = 0
        private var closed = false

        init(reader: SFTPDirectoryReader) {
            self.reader = reader
        }

        public func next() async throws -> SFTPEntry? {
            try Task.checkCancellation()
            guard !closed else { return nil }
            while index >= batch.count {
                guard let next = try await reader.nextBatch() else {
                    return nil
                }
                guard !closed else { return nil }
                batch = next
                index = 0
            }
            defer { index += 1 }
            return batch[index]
        }

        /// Closes the remote handle before the loop ends.
        public func close() async {
            closed = true
            batch = []
            index = 0
            await reader.close()
        }
    }
}

/// Entries of a remote directory in the batches the server sends.
public struct SFTPDirectoryBatches: AsyncSequence, Sendable {
    public typealias Element = [SFTPEntry]

    let client: SFTPClient
    let path: SFTPPath

    public func makeAsyncIterator() -> Iterator {
        Iterator(reader: SFTPDirectoryReader(client: client, path: path))
    }

    public final class Iterator: AsyncIteratorProtocol, Sendable {
        private let reader: SFTPDirectoryReader

        init(reader: SFTPDirectoryReader) {
            self.reader = reader
        }

        public func next() async throws -> [SFTPEntry]? {
            try await reader.nextBatch()
        }

        public func close() async {
            await reader.close()
        }
    }
}

extension SFTPClient {
    public nonisolated func directoryEntries(at path: some SFTPPathConvertible) -> SFTPDirectoryListing {
        SFTPDirectoryListing(client: self, path: path.sftpPath)
    }

    public nonisolated func directoryBatches(at path: some SFTPPathConvertible) -> SFTPDirectoryBatches {
        SFTPDirectoryBatches(client: self, path: path.sftpPath)
    }

    /// Every entry of a directory, names unchecked, so the caller can reject
    /// a hostile name for that entry alone.
    func uncheckedEntries(at path: SFTPPath, limit: Int = 1_000_000) async throws -> [SFTPEntry] {
        let reader = SFTPDirectoryReader(client: self, path: path, validatesNames: false, maximumEntries: limit)
        var entries: [SFTPEntry] = []
        do {
            while let batch = try await reader.nextBatch() {
                entries.append(contentsOf: batch)
            }
        } catch {
            await reader.close()
            throw error
        }
        return entries
    }

    /// Loads a whole directory. Use directoryEntries for large ones. A
    /// listing of more than limit entries fails with directoryTooLarge, which
    /// also ends a server that never stops sending.
    public func contentsOfDirectory(
        at path: some SFTPPathConvertible, limit: Int = 1_000_000
    ) async throws -> [SFTPEntry] {
        let reader = SFTPDirectoryReader(client: self, path: path.sftpPath, maximumEntries: limit)
        var entries: [SFTPEntry] = []
        do {
            while let batch = try await reader.nextBatch() {
                entries.append(contentsOf: batch)
            }
        } catch {
            await reader.close()
            throw error
        }
        return entries
    }
}
