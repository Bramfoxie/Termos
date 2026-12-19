import Foundation

extension SFTPClient {
    /// Downloads one regular file into `write`, in order, and returns the number of bytes.
    /// Reading goes on until the server reports the end, so a file that is longer than its
    /// listed size, such as one in /proc, arrives whole. One that ends before that size fails
    /// with sizeMismatch.
    ///
    /// `willStart` receives the listed size before the file is opened and `willRead` runs
    /// before each read request. Both can stop the download. Errors of all three are rethrown.
    @discardableResult
    public func download(
        remotePath: some SFTPPathConvertible,
        willStart: @Sendable (_ size: UInt64?) async throws -> Void = { _ in },
        willRead: @Sendable () async throws -> Void = {},
        into write: @Sendable (Data) async throws -> Void
    ) async throws -> UInt64 {
        let remote = remotePath.sftpPath
        // Before the open, which can block for ever on a FIFO.
        let listed = try await stat(remote)
        try requireRegularFile(listed, at: remote)
        try await willStart(listed.size)
        let options = SFTPTransferOptions()
        let chunk = effectiveChunk(options, limits: try await transferLimits(), writing: false)
        let handle = try await open(remote, flags: [.read])
        do {
            let attributes = try await fstat(handle)
            try requireRegularFile(attributes, at: remote)
            let size = attributes.size
            var offset = try await pull(
                handle: handle, from: 0, total: size ?? 0, depth: options.pipelineDepth, chunk: chunk,
                willRead: willRead
            ) { _, data in
                try await write(data)
            }
            while true {
                try await willRead()
                let data = try await read(handle, offset: offset, length: chunk)
                if data.isEmpty { break }
                try await write(data)
                offset += UInt64(data.count)
            }
            if let size, offset < size {
                throw SFTPError.sizeMismatch(path: remote.string, expected: size, actual: offset)
            }
            await closeQuietly(handle)
            return offset
        } catch {
            await closeQuietly(handle)
            throw error
        }
    }

    private func requireRegularFile(_ attributes: SFTPAttributes, at path: SFTPPath) throws {
        if let type = attributes.fileType, type != .regularFile {
            throw SFTPError.typeMismatch(path: path.string)
        }
    }
}
