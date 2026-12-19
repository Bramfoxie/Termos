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
        if let expected = options.expectedLocalDirectory {
            let opened = try await LocalIO().run { try directory.stat() }
            guard opened.device == expected.device, opened.inode == expected.inode else {
                throw localFailure(parent, ENOTDIR)
            }
        }
        let mask = LocalCreationMask()
        if !created.isEmpty {
            _ = try await LocalIO().run { try mask.resolve(in: directory) }
        }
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
    /// they are missing. Retains their descriptors until mode finalization.
    func prepareDirectory(path: String) async throws -> (LocalDirectory, [LocalDirectory]) {
        try await LocalIO().run {
            try LocalDirectory.openCreatingPrivateParents(path: path)
        }
    }

    /// Gives directories made for a download the permissions a new directory
    /// gets, innermost first. Until then nobody else can enter them.
    func finishCreatedDirectories(_ directories: [LocalDirectory], mask: LocalCreationMask) async {
        guard !directories.isEmpty, let mask = mask.value else { return }
        _ = try? await LocalIO().run {
            for directory in directories.reversed() {
                try? directory.setPermissions(0o777 & ~mask)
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
        mask: LocalCreationMask,
        created: CreatedInodes? = nil
    ) async throws -> SFTPTransferOutcome {
        let identity = try options.requireResumeIdentity()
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
            case .fail, .resume:
                throw SFTPError.conflict(path: display)
            case .skip:
                return .skipped(.alreadyExists)
            case .overwrite:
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
            let permissionsMask = try await io.run { try mask.resolve(in: directory) }
            let outcome = try await receive(
                handle: handle, remote: remote, attributes: remoteAttributes, existing: existing,
                into: directory, name: name, display: display, options: options, chunk: chunk,
                tracker: tracker, io: io, mask: permissionsMask, created: created, identity: identity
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
        created: CreatedInodes?,
        identity: String?
    ) async throws -> SFTPTransferOutcome {
        let remoteSize = attributes.size
        let depth = options.pipelineDepth
        let resuming = identity != nil
        let atomic = options.atomic || existing != nil || resuming
        let key = identity.map {
            ResumeKey(
                identity: $0, path: remote.bytes, size: remoteSize ?? 0, modified: attributes.modifiedAt ?? 0
            )
        }
        let partialName = key?.stagingName(for: name) ?? (atomic ? PartialName.random(for: name) : name)

        var startOffset: UInt64 = 0
        var createdNew = false
        let file: LocalFileHandle
        if let key {
            let opened = try await openResumablePartial(
                key: key, directory: directory, partialName: partialName, display: display,
                fullDurability: options.fullDurability, io: io
            )
            file = opened
            do {
                startOffset = try await verifiedResumePoint(
                    file: file, handle: handle, remoteSize: remoteSize, depth: depth, chunk: chunk, io: io
                )
            } catch {
                try? file.close()
                throw error
            }
        } else {
            file = try await io.run {
                try directory.createPrivateFile(partialName)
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
                handle: handle, from: startOffset, total: remoteSize, depth: depth, chunk: chunk
            ) { position, data in
                try await io.run { try file.write(offset: position, data: data) }
                tracker.advance(bytes: UInt64(data.count))
            }
            if let remoteSize, written != remoteSize {
                throw SFTPError.sizeMismatch(path: display, expected: remoteSize, actual: written)
            }
            try await io.run { try file.truncate(to: written) }
        } catch {
            try? file.close()
            if !keepsPartial, createdNew {
                try? await io.run { try directory.unlink(partialName) }
            }
            throw error
        }

        let attributeError: SFTPError?
        do {
            // The partial stays open, and locked, until it has its final name.
            try await io.run { try file.synchronize(fullDurability: options.fullDurability) }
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
            attributeError = await applyLocalAttributes(
                to: file, from: attributes, preserve: options.preserveAttributes,
                mask: mask, io: io
            )
            try await io.run { try file.close() }
            if key != nil {
                try? await io.run { try directory.unlink(ResumeKey.recordName(for: partialName)) }
            }
            if options.fullDurability {
                try? await io.run { try directory.synchronize() }
            }
        } catch {
            try? file.close()
            if !keepsPartial, atomic || createdNew {
                try? await io.run { try directory.unlink(partialName) }
            }
            throw error
        }
        return .transferred(bytes: written - startOffset, attributeError: attributeError)
    }

    /// Opens the partial this key names, creating it with its record when
    /// there is none, and locks it. A file with that name and no matching
    /// record was not made by this package and is never touched.
    private func openResumablePartial(
        key: ResumeKey,
        directory: LocalDirectory,
        partialName: Data,
        display: String,
        fullDurability: Bool,
        io: LocalIO
    ) async throws -> LocalFileHandle {
        try await io.run {
            let recordName = ResumeKey.recordName(for: partialName)
            let partial = try directory.stat(partialName)
            if try directory.stat(recordName) != nil {
                let record = try directory.openFile(recordName, flags: O_RDONLY)
                defer { try? record.close() }
                guard try key.matches(record.read(offset: 0, length: ResumeKey.maximumRecordSize + 1)) else {
                    throw SFTPError.conflict(path: display)
                }
                try record.setPermissions(0o600)
            } else {
                guard partial == nil else {
                    throw SFTPError.conflict(path: display)
                }
                let bytes = try key.record()
                let record = try directory.createPrivateFile(recordName)
                defer { try? record.close() }
                try record.write(offset: 0, data: bytes)
                if fullDurability {
                    try record.synchronize(fullDurability: true)
                }
            }
            if let partial {
                guard partial.isRegularFile else { throw SFTPError.conflict(path: display) }
                if partial.mode & 0o200 == 0 {
                    let readable = try directory.openFile(partialName, flags: O_RDONLY)
                    defer { try? readable.close() }
                    guard try readable.lockExclusively(), try directory.stat(partialName)?.id == readable.stat().id else {
                        throw SFTPError.partialInUse(path: display)
                    }
                    try readable.setPermissions(0o600)
                }
            }
            let file = try partial == nil
                ? directory.createPrivateFile(partialName)
                : directory.openFile(partialName, flags: O_RDWR)
            do {
                guard try file.lockExclusively(), try directory.stat(partialName)?.id == file.stat().id else {
                    throw SFTPError.partialInUse(path: display)
                }
                try file.setPermissions(0o600)
            } catch {
                try? file.close()
                throw error
            }
            return file
        }
    }

    /// Where to continue a locked partial. Its last megabyte must equal the
    /// same range of the source, otherwise it is emptied. The point is moved
    /// back by one window so that bytes written just before an interruption
    /// are fetched again.
    private func verifiedResumePoint(
        file: LocalFileHandle,
        handle: SFTPHandle,
        remoteSize: UInt64?,
        depth: Int,
        chunk: Int,
        io: LocalIO
    ) async throws -> UInt64 {
        let size = try await io.run { try file.stat().size }
        guard size > 0 else {
            return 0
        }
        if let remoteSize, size <= remoteSize, try await tailMatches(
            file: file, handle: handle, size: size, chunk: chunk, io: io
        ) {
            return Self.resumePoint(size: size, depth: depth, chunk: chunk)
        }
        try await io.run { try file.truncate(to: 0) }
        return 0
    }

    private func tailMatches(
        file: LocalFileHandle, handle: SFTPHandle, size: UInt64, chunk: Int, io: LocalIO
    ) async throws -> Bool {
        var offset = size - min(size, ResumeKey.verifiedTail)
        while offset < size {
            let length = Int(min(UInt64(chunk), size - offset))
            let remote = try await read(handle, offset: offset, length: length)
            guard !remote.isEmpty else {
                return false
            }
            let position = offset
            let local = try await io.run { try file.read(offset: position, length: remote.count) }
            guard local == remote else {
                return false
            }
            offset += UInt64(remote.count)
        }
        return true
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
    /// data grow without bound. `willRead` runs before each request. Returns
    /// the offset after the last byte written.
    func pull(
        handle: SFTPHandle,
        from startOffset: UInt64,
        total: UInt64?,
        depth: Int,
        chunk: Int,
        willRead: @Sendable () async throws -> Void = {},
        write: @Sendable (_ offset: UInt64, _ data: Data) async throws -> Void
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
                    try await willRead()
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
                        try await willRead()
                        group.addTask {
                            let bytes = try await self.read(handle, offset: offset, length: missing)
                            return ReadChunk(offset: offset, requested: missing, bytes: bytes)
                        }
                    }
                }
                while let data = staged.removeValue(forKey: nextWrite) {
                    try await write(nextWrite, data)
                    nextWrite += UInt64(data.count)
                }
            }
        }
        guard staged.isEmpty else {
            throw SFTPError.unexpectedEndOfFile
        }
        return nextWrite
    }
}
