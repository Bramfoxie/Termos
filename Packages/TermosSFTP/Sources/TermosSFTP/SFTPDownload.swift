import Foundation

private struct ReadChunk: Sendable {
    var offset: UInt64
    var requested: Int
    var bytes: Data
}

extension SFTPClient {
    /// Downloads one file. Local names are resolved below the target's
    /// parent directory without following links, and the target is touched
    /// only after the remote file is open.
    @discardableResult
    public func download(
        remotePath: some SFTPPathConvertible,
        to localURL: URL,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil
    ) async throws -> SFTPTransferOutcome {
        let tracker = TransferTracker(progress: progress)
        defer { tracker.finish() }
        let name = Data(localURL.lastPathComponent.utf8)
        guard !name.isEmpty, localURL.lastPathComponent != "/" else {
            throw localFailure(localURL.path, EINVAL)
        }
        let parent = localURL.deletingLastPathComponent().path
        let directory = try await prepareDirectory(path: parent)
        let mask = try await LocalIO().run { try directory.creationMask() }
        let outcome = try await downloadFile(
            remote: remotePath.sftpPath, into: directory, name: name, display: localURL.lastPathComponent,
            options: options, tracker: tracker, mask: mask
        )
        tracker.fileFinished()
        tracker.finishDiscovery()
        return outcome
    }

    func prepareDirectory(path: String) async throws -> LocalDirectory {
        try await LocalIO().run {
            do {
                try FileManager.default.createDirectory(
                    atPath: path, withIntermediateDirectories: true
                )
            } catch {
                throw localFailure(path, (error as NSError).code == NSFileWriteFileExistsError ? EEXIST : EIO)
            }
            return try LocalDirectory.open(path: path)
        }
    }

    func downloadFile(
        remote: SFTPPath,
        into directory: LocalDirectory,
        name: Data,
        display: String,
        options: SFTPTransferOptions,
        tracker: TransferTracker,
        mask: UInt32
    ) async throws -> SFTPTransferOutcome {
        let io = LocalIO()
        let existing = try await io.run { try directory.stat(name) }
        if let existing {
            if !existing.isRegularFile, !existing.isSymbolicLink {
                throw SFTPError.typeMismatch(path: display)
            }
            switch options.conflict {
            case .fail:
                throw SFTPError.conflict(path: display)
            case .skip:
                return .skipped(.alreadyExists)
            case .overwrite, .resume:
                break
            }
        }
        let limits = await transferLimits()
        let chunk = effectiveChunk(options, limits: limits, writing: false)
        let handle = try await open(remote, flags: [.read])
        do {
            let remoteAttributes = try await fstat(handle)
            if let type = remoteAttributes.fileType, type != .regularFile {
                throw SFTPError.typeMismatch(path: remote.string)
            }
            if !tracker.isTreeTransfer {
                tracker.discover(bytes: remoteAttributes.size ?? 0, files: 1)
            }
            tracker.begin(display)
            let outcome = try await receive(
                handle: handle, remote: remote, attributes: remoteAttributes, existing: existing,
                into: directory, name: name, display: display, options: options, chunk: chunk,
                tracker: tracker, io: io, mask: mask
            )
            await closeQuietly(handle)
            return outcome
        } catch {
            await closeQuietly(handle)
            throw error
        }
    }

    private func receive(
        handle: SFTPHandle,
        remote: SFTPPath,
        attributes: SFTPAttributes,
        existing: LocalStat?,
        into directory: LocalDirectory,
        name: Data,
        display: String,
        options: SFTPTransferOptions,
        chunk: Int,
        tracker: TransferTracker,
        io: LocalIO,
        mask: UInt32
    ) async throws -> SFTPTransferOutcome {
        let remoteSize = attributes.size
        let depth = options.pipelineDepth
        let resuming = options.conflict == .resume
        let partialName: Data
        if !options.atomic {
            partialName = name
        } else if resuming {
            partialName = PartialName.deterministic(
                for: name, source: remote.bytes, size: remoteSize ?? 0, modified: attributes.modifiedAt ?? 0
            )
        } else {
            partialName = PartialName.random(for: name)
        }

        var startOffset: UInt64 = 0
        var createdNew = false
        let file: LocalFileHandle
        if resuming, let existing {
            guard existing.isRegularFile, let remoteSize else {
                throw SFTPError.conflict(path: display)
            }
            if existing.size == remoteSize {
                tracker.advance(bytes: remoteSize)
                return .skipped(.alreadyComplete)
            }
            guard !options.atomic, existing.size < remoteSize else {
                throw SFTPError.conflict(path: display)
            }
            file = try await io.run { try directory.openFile(name, flags: O_RDWR) }
            startOffset = Self.resumePoint(size: existing.size, depth: depth, chunk: chunk)
        } else if resuming, options.atomic {
            let partial = try await io.run { try directory.stat(partialName) }
            if let partial, partial.isRegularFile, let remoteSize, partial.size <= remoteSize {
                file = try await io.run { try directory.openFile(partialName, flags: O_RDWR) }
                startOffset = Self.resumePoint(size: partial.size, depth: depth, chunk: chunk)
            } else {
                if partial != nil {
                    try await io.run { try directory.unlink(partialName) }
                }
                file = try await io.run {
                    try directory.openFile(partialName, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
                }
                createdNew = true
            }
        } else if options.atomic {
            file = try await io.run {
                try directory.openFile(partialName, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
            }
            createdNew = true
        } else if let existing {
            if existing.isSymbolicLink {
                try await io.run { try directory.unlink(name) }
                file = try await io.run {
                    try directory.openFile(name, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
                }
                createdNew = true
            } else {
                file = try await io.run { try directory.openFile(name, flags: O_RDWR | O_TRUNC) }
            }
        } else {
            file = try await io.run {
                try directory.openFile(name, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
            }
            createdNew = true
        }

        let keepsPartial = resuming
        let written: UInt64
        do {
            tracker.advance(bytes: startOffset)
            written = try await pull(
                handle: handle, from: startOffset, total: remoteSize, file: file, io: io,
                depth: depth, chunk: chunk, tracker: tracker
            )
            if let remoteSize, written != remoteSize {
                throw SFTPError.unexpectedEndOfFile
            }
            try await io.run { try file.truncate(to: written) }
        } catch {
            try? file.close()
            if !keepsPartial, createdNew {
                try? await io.run { try directory.unlink(partialName) }
            }
            throw error
        }

        let attributeError = await applyLocalAttributes(
            to: file, from: attributes, preserve: options.preserveAttributes,
            isNew: createdNew || options.atomic, mask: mask, io: io
        )
        do {
            try await io.run {
                try file.synchronize()
                try file.close()
            }
            if options.atomic {
                try await io.run {
                    try directory.rename(
                        from: partialName, to: name, replacing: options.conflict == .overwrite
                    )
                }
            }
            try? await io.run { try directory.synchronize() }
        } catch {
            try? file.close()
            if !keepsPartial, options.atomic || createdNew {
                try? await io.run { try directory.unlink(partialName) }
            }
            throw error
        }
        return .transferred(bytes: written - startOffset, attributeError: attributeError)
    }

    private func applyLocalAttributes(
        to file: LocalFileHandle,
        from attributes: SFTPAttributes,
        preserve: Bool,
        isNew: Bool,
        mask: UInt32,
        io: LocalIO
    ) async -> SFTPError? {
        var failure: SFTPError?
        if preserve || isNew {
            let mode: UInt32
            if preserve, let permissions = attributes.permissions {
                mode = permissions & 0o777 & ~mask
            } else if let permissions = attributes.permissions {
                mode = permissions & 0o666 & ~mask
            } else {
                mode = 0o600
            }
            do {
                try await io.run { try file.setPermissions(mode) }
            } catch let error as SFTPError {
                if preserve {
                    failure = error
                }
            } catch {}
        }
        if preserve, let modified = attributes.modifiedAt {
            let accessed = attributes.accessedAt ?? modified
            do {
                try await io.run {
                    try file.setTimes(accessed: Int(accessed), modified: Int(modified))
                }
            } catch let error as SFTPError {
                failure = failure ?? error
            } catch {}
        }
        return failure
    }

    /// Reads the remote file with pipelined requests and writes the chunks in
    /// order. Requests stop while the oldest unwritten byte is a window
    /// behind the newest requested one, so a late reply cannot make staged
    /// data grow without bound. Returns the offset after the last byte
    /// written.
    private func pull(
        handle: SFTPHandle,
        from startOffset: UInt64,
        total: UInt64?,
        file: LocalFileHandle,
        io: LocalIO,
        depth: Int,
        chunk: Int,
        tracker: TransferTracker
    ) async throws -> UInt64 {
        let window = UInt64(depth) * UInt64(chunk)
        let limit = total ?? UInt64.max
        var nextOffset = startOffset
        var nextWrite = startOffset
        var staged: [UInt64: Data] = [:]
        var finished = false
        try await withThrowingTaskGroup(of: ReadChunk.self) { group in
            var inFlight = 0
            while !finished || inFlight > 0 {
                while inFlight < depth, !finished, nextOffset < limit, nextOffset - nextWrite < window {
                    let remaining = limit - nextOffset
                    let length = remaining > UInt64(chunk) ? chunk : Int(remaining)
                    let offset = nextOffset
                    nextOffset += UInt64(length)
                    inFlight += 1
                    group.addTask {
                        let bytes = try await self.read(handle, offset: offset, length: length)
                        return ReadChunk(offset: offset, requested: length, bytes: bytes)
                    }
                }
                if inFlight == 0 {
                    break
                }
                guard let received = try await group.next() else {
                    break
                }
                inFlight -= 1
                guard received.bytes.count <= received.requested else {
                    throw SFTPError.badMessage
                }
                if received.bytes.isEmpty {
                    finished = true
                } else {
                    staged[received.offset] = received.bytes
                    if received.bytes.count < received.requested {
                        let missing = received.requested - received.bytes.count
                        let offset = received.offset + UInt64(received.bytes.count)
                        inFlight += 1
                        group.addTask {
                            let bytes = try await self.read(handle, offset: offset, length: missing)
                            return ReadChunk(offset: offset, requested: missing, bytes: bytes)
                        }
                    }
                }
                while let data = staged.removeValue(forKey: nextWrite) {
                    let position = nextWrite
                    try await io.run { try file.write(offset: position, data: data) }
                    nextWrite += UInt64(data.count)
                    tracker.advance(bytes: UInt64(data.count))
                }
            }
        }
        guard staged.isEmpty else {
            throw SFTPError.unexpectedEndOfFile
        }
        return nextWrite
    }
}
