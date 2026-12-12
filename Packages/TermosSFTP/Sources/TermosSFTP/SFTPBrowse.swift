import Foundation

/// Async sequence over the entries of a remote directory. The handle opens on
/// first iteration and closes at the end; close the iterator when stopping
/// early, otherwise the remote handle stays open until the server gives up.
/// Dot entries are skipped: they are never transfer targets.
public struct SFTPDirectorySequence: AsyncSequence, Sendable {
    public typealias Element = SFTPEntry

    let client: SFTPClient
    let path: String

    public func makeAsyncIterator() -> Iterator {
        Iterator(client: client, path: path)
    }

    public struct Iterator: AsyncIteratorProtocol, Sendable {
        let client: SFTPClient
        let path: String
        private var handle: SFTPHandle?
        private var buffer: [SFTPEntry] = []
        private var finished = false

        public mutating func next() async throws -> SFTPEntry? {
            do {
                while !finished {
                    if handle == nil {
                        handle = try await client.openDirectory(path)
                    }
                    if buffer.isEmpty {
                        guard let entries = try await client.readDirectory(handle!) else {
                            finished = true
                            try await client.closeHandle(handle!)
                            handle = nil
                            return nil
                        }
                        buffer = entries.filter { $0.name.bytes != Data([0x2E]) && $0.name.bytes != Data([0x2E, 0x2E]) }
                        continue
                    }
                    return buffer.removeFirst()
                }
                return nil
            } catch {
                await abandon()
                throw error
            }
        }

        /// Best effort close for early exit. Errors are ignored.
        public mutating func close() async {
            await abandon()
        }

        private mutating func abandon() async {
            let handle = self.handle
            self.handle = nil
            finished = true
            buffer.removeAll()
            if let handle {
                await Task.detached { [client] in
                    await client.closeQuietly(handle)
                }.value
            }
        }
    }
}

extension SFTPClient {
    public nonisolated func directoryEntries(at path: String) -> SFTPDirectorySequence {
        SFTPDirectorySequence(client: self, path: path)
    }

    public func contentsOfDirectory(at path: String) async throws -> [SFTPEntry] {
        var iterator = directoryEntries(at: path).makeAsyncIterator()
        var entries: [SFTPEntry] = []
        while let entry = try await iterator.next() {
            entries.append(entry)
        }
        return entries
    }
}

func validatedEntryName(_ name: String, in directory: String) throws -> String {
    guard !name.isEmpty, name != ".", name != "..",
        !name.contains("/"), !name.contains("\0")
    else {
        throw SFTPError.pathEscapesBase(path: directory + "/" + name)
    }
    return name
}
