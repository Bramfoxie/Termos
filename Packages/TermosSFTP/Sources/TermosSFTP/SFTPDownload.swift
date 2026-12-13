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
        let (directory, created) = try await prepareDirectory(path: parent)
        let mask = try await LocalIO().run { try directory.creationMask() }
        let outcome: SFTPTransferOutcome
        do {
            outcome = try await downloadFile(
                remote: remotePath.sftpPath, into: directory, name: name, display: localURL.lastPathComponent,
                options: options, tracker: tracker, mask: mask
            )
        } catch {
            await finishCreatedDirectories(created, mask: mask)
            throw error
        }
        await finishCreatedDirectories(created, mask: mask)
        tracker.fileFinished()
        tracker.finishDiscovery()
        return outcome
    }

    /// Opens the directory, creating it and its parents private (0700) when
    /// they are missing. Returns the paths that were created.
    func prepareDirectory(path: String) async throws -> (LocalDirectory, [String]) {
        try await LocalIO().run {
            let created = try createPrivateDirectories(path)
            return (try LocalDirectory.open(path: path), created)
        }
    }

    /// Gives directories made for a download the permissions a new directory
    /// gets, innermost first. Until then nobody else can enter them.
    func finishCreatedDirectories(_ paths: [String], mask: UInt32) async {
        _ = try? await LocalIO().run {
            for path in paths.reversed() {
                try LocalDirectory.open(path: path).setPermissions(0o777 & ~mask)
            }
        }
    }

    func downloadFile(
        remote: SFTPPath,
        into directory: LocalDirectory,
        name: Data,
        display: String,
        options: SFTPTransferOptions,
        tracker: TransferTracker,
        mask: UInt32,
        created: CreatedInodes? = nil
    ) async throws -> SFTPTransferOutcome {
        let io = LocalIO()
        let existing = try await io.run { try directory.stat(name) }
        if let existing {
            if created?.contains(existing.id) == true {
                throw SFTPError.nameCollision(path: display)
            }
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
        let limits = try await transferLimits()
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
                tracker: tracker, io: io, mask: mask, created: created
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
        mask: UInt32,
        created: CreatedInodes?
    ) async throws -> SFTPTransferOutcome {
        let remoteSize = attributes.size
        let depth = options.pipelineDepth
        let resuming = options.conflict == .resume
        let atomic = options.atomic || (existing != nil && !resuming)
        let partialName: Data
        if !atomic {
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
            guard !atomic, existing.size < remoteSize else {
                throw SFTPError.conflict(path: display)
            }
            file = try await io.run { try directory.openFile(name, flags: O_RDWR) }
            startOffset = Self.resumePoint(size: existing.size, depth: depth, chunk: chunk)
        } else if resuming, atomic {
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
        } else if atomic {
            file = try await io.run {
                try directory.openFile(partialName, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
            }
            createdNew = true
        } else {
            file = try await io.run {
                try directory.openFile(name, flags: O_RDWR | O_CREAT | O_EXCL, mode: 0o600)
            }
            createdNew = true
        }

        let keepsPartial = resuming
        if let created {
            created.insert(try await io.run { try file.stat().id })
        }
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
            mask: mask, io: io
        )
        do {
            try await io.run {
                try file.synchronize()
                try file.close()
            }
            if atomic {
                try await io.run {
                    if let created, let current = try directory.stat(name), created.contains(current.id) {
                        throw SFTPError.nameCollision(path: display)
                    }
                    try directory.rename(
                        from: partialName, to: name, replacing: options.conflict == .overwrite
                    )
                }
            }
            try? await io.run { try directory.synchronize() }
        } catch {
            try? file.close()
            if !keepsPartial, atomic || createdNew {
                try? await io.run { try directory.unlink(partialName) }
            }
            throw error
        }
        return .transferred(bytes: written - startOffset, attributeError: attributeError)
    }

    /// Sets the final mode: the remote mode without the mask, never wider
    /// than the remote one. The file is 0600 until this point. Times follow
    /// only when attributes are preserved.
    private func applyLocalAttributes(
        to file: LocalFileHandle,
        from attributes: SFTPAttributes,
        preserve: Bool,
        mask: UInt32,
        io: LocalIO
    ) async -> SFTPError? {
        var failure: SFTPError?
        let mode = (attributes.permissions ?? 0o600) & 0o777 & ~mask
        do {
            try await io.run { try file.setPermissions(mode) }
        } catch let error as SFTPError {
            failure = error
        } catch {}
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
