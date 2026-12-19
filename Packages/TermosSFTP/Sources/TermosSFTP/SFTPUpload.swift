import Foundation

extension SFTPClient {
    /// Uploads one regular file. A FIFO, socket, device or directory fails
    /// with a typed error instead of blocking or reading garbage.
    @discardableResult
    public func upload(
        localURL: URL,
        to remotePath: some SFTPPathConvertible,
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
        let directory = try await LocalIO().run { try LocalDirectory.open(path: parent) }
        let outcome = try await uploadFile(
            from: directory, name: name, followLinks: true, to: remotePath.sftpPath,
            display: localURL.lastPathComponent, options: options, tracker: tracker
        )
        tracker.fileFinished()
        tracker.finishDiscovery()
        return outcome
    }

    /// Uploads what `next` produces until it returns empty data, replacing an existing file
    /// or link. The data is staged beside the target and published only when complete. A
    /// replaced file keeps its mode and a new one gets `newFileMode`.
    ///
    /// `next` is asked for at most `maximumLength` bytes at a time. `didWrite` receives the size
    /// of each piece the server confirmed. `willPublish` receives the size of the staged file and
    /// can still stop the upload. Errors of `next` and `willPublish` are rethrown.
    @discardableResult
    public func upload(
        to remotePath: some SFTPPathConvertible,
        newFileMode: UInt32 = 0o644,
        willPublish: @Sendable (_ size: UInt64) async throws -> Void = { _ in },
        didWrite: @Sendable (_ bytes: Int) -> Void = { _ in },
        from next: @Sendable (_ maximumLength: Int) async throws -> Data
    ) async throws -> (bytes: UInt64, attributeError: SFTPError?) {
        let remote = remotePath.sftpPath
        let name = remote.lastComponent.bytes
        guard !name.isEmpty else { throw SFTPError.typeMismatch(path: remote.string) }
        var mode = newFileMode
        if var existing = try await lstatIfPresent(remote) {
            if existing.isDirectory {
                throw SFTPError.typeMismatch(path: remote.string)
            }
            if existing.isSymbolicLink, let followed = try? await stat(remote) {
                existing = followed
            }
            if !existing.isSymbolicLink, let permissions = existing.permissions {
                mode = permissions & 0o7777
            }
        }
        let options = SFTPTransferOptions()
        let chunk = effectiveChunk(options, limits: try await transferLimits(), writing: true)
        let staged = StagedUpload(
            remote: remote, target: remote.parent.appending(SFTPPath(bytes: PartialName.random(for: name))),
            atomic: true, flags: [.write, .create, .exclusive], openMode: 0o600, finalMode: mode,
            appliesCreationMask: false, times: nil, replacing: true, keepsPartial: false
        )
        let written = try await writeStaged(staged, willPublish: willPublish) { handle in
            try await push(handle: handle, depth: options.pipelineDepth, chunk: chunk, didWrite: didWrite, from: next)
        }
        return (written.size, written.attributeError)
    }

    /// Removes this source's resume record if the target exists and the staging file is gone.
    /// Used by callers that recognize a previously published upload without calling `upload` again.
    @discardableResult
    public func removeStaleUploadResumeRecord(
        localURL: URL, to remotePath: some SFTPPathConvertible, resumeIdentity: String
    ) async throws -> Bool {
        guard !resumeIdentity.isEmpty else { throw SFTPError.resumeIdentityRequired }
        let local = try await LocalIO().run {
            let directory = try LocalDirectory.open(path: localURL.deletingLastPathComponent().path)
            let name = Data(localURL.lastPathComponent.utf8)
            return try directory.stat(name, followLinks: true)
        }
        let remote = remotePath.sftpPath
        guard let local, local.isRegularFile, let existing = try await lstatIfPresent(remote) else { return false }
        return try await removeStaleUploadResumeRecord(
            key: uploadResumeKey(identity: resumeIdentity, path: remote, local: local), at: remote, existing: existing
        )
    }

    func uploadFile(
        from directory: LocalDirectory,
        name: Data,
        followLinks: Bool,
        to remote: SFTPPath,
        display: String,
        options: SFTPTransferOptions,
        tracker: TransferTracker,
        refusesRemoteLinks: Bool = false
    ) async throws -> SFTPTransferOutcome {
        let identity = try options.requireResumeIdentity()
        let io = LocalIO()
        let source = try await io.run { () -> (LocalFileHandle, LocalStat) in
            if let info = try directory.stat(name, followLinks: followLinks) {
                if info.isDirectory {
                    throw SFTPError.typeMismatch(path: display)
                }
                guard info.isRegularFile else {
                    throw SFTPError.unsupportedFileType(path: display)
                }
            }
            let file = try directory.openFile(name, flags: O_RDONLY, followLinks: followLinks)
            let info = try file.stat()
            guard info.isRegularFile else {
                throw SFTPError.unsupportedFileType(path: display)
            }
            return (file, info)
        }
        let file = source.0
        let local = source.1
        defer { try? file.close() }

        let key = identity.map { uploadResumeKey(identity: $0, path: remote, local: local) }
        let existing = try await lstatIfPresent(remote)
        if let existing {
            if existing.isDirectory || (refusesRemoteLinks && existing.isSymbolicLink) {
                throw SFTPError.typeMismatch(path: remote.string)
            }
            switch options.conflict {
            case .resume:
                if let key {
                    _ = try await removeStaleUploadResumeRecord(key: key, at: remote, existing: existing)
                }
                throw SFTPError.conflict(path: remote.string)
            case .fail:
                throw SFTPError.conflict(path: remote.string)
            case .skip:
                return .skipped(.alreadyExists)
            case .overwrite:
                break
            }
        }
        if !tracker.isTreeTransfer {
            tracker.discover(bytes: local.size, files: 1)
        }
        tracker.begin(display)

        let limits = try await transferLimits()
        let chunk = effectiveChunk(options, limits: limits, writing: true)
        let depth = options.pipelineDepth
        let resuming = identity != nil
        // An existing name is never opened for writing: the data is staged
        // under another name and renamed over it, so a link or a file that
        // others hold open is replaced instead of written through.
        let atomic = options.atomic || existing != nil || resuming
        let directoryPath = remote.parent
        let remoteName = remote.lastComponent.bytes
        let partialName = key?.stagingName(for: remoteName) ?? (atomic ? PartialName.random(for: remoteName) : remoteName)
        let target = atomic ? directoryPath.appending(SFTPPath(bytes: partialName)) : remote
        let recordPath = directoryPath.appending(SFTPPath(bytes: ResumeKey.recordName(for: partialName)))
        if key != nil {
            guard resumeRegistry.claim(target.bytes) else {
                throw SFTPError.partialInUse(path: remote.string)
            }
        }
        defer {
            if key != nil {
                resumeRegistry.release(target.bytes)
            }
        }

        var startOffset: UInt64 = 0
        var flags: SFTPOpenFlags = [.write, .create, .exclusive]
        if let key {
            let readChunk = effectiveChunk(options, limits: limits, writing: false)
            (startOffset, flags) = try await prepareRemotePartial(
                key: key, target: target, record: recordPath, remote: remote, local: file, size: local.size,
                depth: depth, chunk: chunk, readChunk: readChunk, io: io
            )
        }
        let requestedMode = local.mode & (options.preserveAttributes ? 0o777 : 0o666)
        let requestedTimes = options.preserveAttributes
            ? (accessed: clampedProtocolTime(local.accessedAt), modified: clampedProtocolTime(local.modifiedAt))
            : nil
        let staged = StagedUpload(
            remote: remote, target: target, atomic: atomic, flags: flags,
            openMode: atomic ? 0o600 : requestedMode, finalMode: requestedMode,
            appliesCreationMask: !options.preserveAttributes && requestedMode != 0, times: requestedTimes,
            replacing: options.conflict == .overwrite, keepsPartial: resuming
        )
        let written = try await writeStaged(staged) { handle in
            tracker.advance(bytes: startOffset)
            try await push(
                handle: handle, from: startOffset, total: local.size, file: file, io: io,
                depth: depth, chunk: chunk, tracker: tracker
            )
            return local.size
        }
        if key != nil {
            try await bestEffort { try await self.remove(recordPath) }
        }
        return .transferred(bytes: local.size - startOffset, attributeError: written.attributeError)
    }

    private struct StagedUpload {
        var remote: SFTPPath
        /// The name that is written, `remote` itself unless `atomic`.
        var target: SFTPPath
        var atomic: Bool
        var flags: SFTPOpenFlags
        var openMode: UInt32
        var finalMode: UInt32
        /// Narrows `finalMode` by the server's creation mask before an atomic publication.
        var appliesCreationMask: Bool
        var times: (accessed: UInt32, modified: UInt32)?
        var replacing: Bool
        var keepsPartial: Bool
    }

    /// Opens the staged file, lets `fill` write it, checks its size, publishes it and sets its
    /// mode and times. `fill` returns the size the file must have.
    private func writeStaged(
        _ staged: StagedUpload,
        willPublish: (UInt64) async throws -> Void = { _ in },
        fill: (SFTPHandle) async throws -> UInt64
    ) async throws -> (size: UInt64, attributeError: SFTPError?) {
        let (remote, target, atomic) = (staged.remote, staged.target, staged.atomic)
        let openAttributes = SFTPAttributes(permissions: staged.openMode)
        let handle: SFTPHandle
        if staged.flags.contains(.create), staged.flags.contains(.exclusive) {
            handle = try await openNewFile(
                target, flags: staged.flags, attributes: openAttributes, removeLateStagingFile: atomic
            )
        } else {
            handle = try await open(target, flags: staged.flags, attributes: openAttributes)
        }
        var attributeError: SFTPError?
        var finalMode: UInt32? = staged.finalMode
        let writtenAttributes: SFTPAttributes
        let size: UInt64
        do {
            if atomic, staged.flags.contains(.create) {
                try await setPrivateModeIfNeeded(handle)
            }
            size = try await fill(handle)
            if serverExtensions.keys.contains("fsync@openssh.com") {
                try await bestEffort { try await self.fsync(handle) }
            }
            writtenAttributes = try await fstat(handle)
            if let written = writtenAttributes.size, written != size {
                throw SFTPError.sizeMismatch(path: remote.string, expected: size, actual: written)
            }
            if atomic {
                if staged.appliesCreationMask {
                    do {
                        finalMode = try await remoteCreationMode(staged.finalMode, in: remote.parent)
                    } catch let error as SFTPError where !isFatalTransferError(error) {
                        finalMode = writtenAttributes.permissions.map { $0 & staged.finalMode }
                        attributeError = error
                    }
                }
                try await willPublish(size)
                try await publishRemoteFile(from: target, to: remote, replacing: staged.replacing)
            }
        } catch {
            await closeQuietly(handle)
            if !staged.keepsPartial {
                await removeQuietly(target)
            }
            throw error
        }
        do {
            let stagedMode = writtenAttributes.permissions.map { $0 & 0o7777 }
            if let finalMode, staged.times != nil || (atomic && finalMode != stagedMode) {
                let attributes = SFTPAttributes(
                    permissions: finalMode, accessedAt: staged.times?.accessed, modifiedAt: staged.times?.modified
                )
                do {
                    try checked(try await exchange(type: .fsetstat, cancellable: false) { writer in
                        writer.writeHandle(handle)
                        writer.writeAttributes(attributes)
                    })
                } catch let error as SFTPError where !isFatalTransferError(error) {
                    attributeError = attributeError ?? error
                }
            }
            try await closeHandle(handle)
        } catch {
            await closeQuietly(handle)
            if !atomic {
                await removeQuietly(target)
            }
            throw error
        }
        return (size, attributeError)
    }

    private func uploadResumeKey(identity: String, path: SFTPPath, local: LocalStat) -> ResumeKey {
        ResumeKey(
            identity: identity, path: path.bytes, size: local.size, modified: clampedProtocolTime(local.modifiedAt),
            local: "\(local.id.device):\(local.id.inode)"
        )
    }

    private func removeStaleUploadResumeRecord(
        key: ResumeKey, at remote: SFTPPath, existing: SFTPAttributes
    ) async throws -> Bool {
        guard existing.isRegularFile, existing.size == key.size else { return false }
        let name = key.stagingName(for: remote.lastComponent.bytes)
        let partial = remote.parent.appending(SFTPPath(bytes: name))
        let record = remote.parent.appending(SFTPPath(bytes: ResumeKey.recordName(for: name)))
        guard resumeRegistry.claim(partial.bytes) else { return false }
        defer { resumeRegistry.release(partial.bytes) }
        guard try await lstatIfPresent(record)?.isRegularFile == true,
              try await lstatIfPresent(partial) == nil else { return false }
        let limits = try await transferLimits()
        let chunk = effectiveChunk(SFTPTransferOptions(), limits: limits, writing: false)
        guard try await remoteBytesMatch(record, key: key, chunk: chunk) else { return false }
        try await remove(record)
        return true
    }

    /// The server applies its creation mask on OPEN, before FSETSTAT can
    /// set the final mode. Only the empty probe is created with wider bits.
    private func remoteCreationMode(_ requested: UInt32, in directory: SFTPPath) async throws -> UInt32 {
        let name = PartialName.random(for: Data("mask".utf8))
        let path = directory.appending(SFTPPath(bytes: name))
        let handle = try await openNewFile(
            path, flags: [.write, .create, .exclusive], attributes: SFTPAttributes(permissions: requested),
            removeLateStagingFile: true
        )
        let info: SFTPAttributes
        do {
            info = try await fstat(handle)
            try await closeHandle(handle)
        } catch {
            await closeQuietly(handle)
            await removeQuietly(path)
            throw error
        }
        try checked(try await exchange(type: .remove, cancellable: false) { $0.writePath(path) })
        guard let mode = info.permissions else { throw SFTPError.unexpectedResponse }
        return mode & requested
    }

    private func setPrivateModeIfNeeded(_ handle: SFTPHandle) async throws {
        if let mode = try await fstat(handle).permissions, mode & 0o7777 != 0o600 {
            try await setStat(handle, attributes: SFTPAttributes(permissions: 0o600))
        }
    }

    /// A partial without a matching record may belong to another transfer.
    private func prepareRemotePartial(
        key: ResumeKey,
        target: SFTPPath,
        record: SFTPPath,
        remote: SFTPPath,
        local: LocalFileHandle,
        size: UInt64,
        depth: Int,
        chunk: Int,
        readChunk: Int,
        io: LocalIO
    ) async throws -> (UInt64, SFTPOpenFlags) {
        let partial = try await lstatIfPresent(target)
        if let existingRecord = try await lstatIfPresent(record) {
            guard existingRecord.isRegularFile, try await remoteBytesMatch(record, key: key, chunk: readChunk) else {
                throw SFTPError.conflict(path: remote.string)
            }
            if let mode = existingRecord.permissions, mode & 0o777 != 0o600 {
                try await setStat(record, attributes: SFTPAttributes(permissions: 0o600))
            }
        } else {
            guard partial == nil else {
                throw SFTPError.conflict(path: remote.string)
            }
            let bytes = try key.record()
            let handle = try await openNewFile(
                record, flags: [.write, .create, .exclusive], attributes: SFTPAttributes(permissions: 0o600),
                removeLateStagingFile: true
            )
            do {
                try await setPrivateModeIfNeeded(handle)
                for offset in stride(from: 0, to: bytes.count, by: chunk) {
                    let end = min(offset + chunk, bytes.count)
                    try await write(handle, offset: UInt64(offset), data: bytes.subdata(in: offset..<end))
                }
                try await closeHandle(handle)
            } catch {
                await closeQuietly(handle)
                await removeQuietly(record)
                throw error
            }
        }
        guard let partial else {
            return (0, [.write, .create, .exclusive])
        }
        guard partial.isRegularFile else {
            throw SFTPError.conflict(path: remote.string)
        }
        if let mode = partial.permissions, mode & 0o777 != 0o600 {
            try await setStat(target, attributes: SFTPAttributes(permissions: 0o600))
        }
        let have = partial.size ?? 0
        guard have > 0 else {
            return (0, [.write])
        }
        guard have <= size else { return (0, [.write, .truncate]) }
        let prefix = try await remoteMatchingPrefix(
            target, size: have, local: local, depth: depth, chunk: readChunk, io: io
        )
        return (prefix, prefix == 0 ? [.write, .truncate] : [.write])
    }

    private func remoteBytesMatch(_ path: SFTPPath, key: ResumeKey, chunk: Int) async throws -> Bool {
        key.matches(try await readRecord(path, chunk: chunk))
    }

    /// The file's content, cut one byte after the largest size a record may have.
    func readRecord(_ path: SFTPPath, chunk: Int) async throws -> Data {
        let handle = try await open(path, flags: [.read])
        do {
            var data = Data()
            let limit = ResumeKey.maximumRecordSize + 1
            while data.count < limit {
                let length = min(chunk, limit - data.count)
                let next = try await read(handle, offset: UInt64(data.count), length: length)
                if next.isEmpty { break }
                guard next.count <= length else { throw SFTPError.badMessage }
                data.append(next)
            }
            await closeQuietly(handle)
            return data
        } catch {
            await closeQuietly(handle)
            throw error
        }
    }

    private func remoteMatchingPrefix(
        _ path: SFTPPath, size: UInt64, local: LocalFileHandle, depth: Int, chunk: Int, io: LocalIO
    ) async throws -> UInt64 {
        let handle = try await open(path, flags: [.read])
        do {
            // The file length can include writes beyond a gap in an interrupted pipeline.
            let prefix = try await withThrowingTaskGroup(of: UInt64?.self) { group in
                var offset: UInt64 = 0
                while offset < size {
                    for _ in 0..<depth where offset < size {
                        let start = offset
                        let length = Int(min(UInt64(chunk), size - offset))
                        offset += UInt64(length)
                        group.addTask {
                            try await self.firstUploadMismatch(
                                handle, local: local, offset: start, length: length, io: io
                            )
                        }
                    }
                    var first = offset
                    for try await mismatch in group {
                        if let mismatch { first = min(first, mismatch) }
                    }
                    if first < offset { return first }
                }
                return size
            }
            await closeQuietly(handle)
            return prefix
        } catch {
            await closeQuietly(handle)
            throw error
        }
    }

    private func firstUploadMismatch(
        _ handle: SFTPHandle, local: LocalFileHandle, offset: UInt64, length: Int, io: LocalIO
    ) async throws -> UInt64? {
        var compared = 0
        while compared < length {
            let position = offset + UInt64(compared)
            let remote = try await read(handle, offset: position, length: length - compared)
            guard remote.count <= length - compared else { throw SFTPError.badMessage }
            guard !remote.isEmpty else { return position }
            let mine = try await io.run { try local.read(offset: position, length: remote.count) }
            if mine != remote {
                let matching = zip(mine, remote).prefix { $0.0 == $0.1 }.count
                return position + UInt64(matching)
            }
            compared += remote.count
        }
        return nil
    }

    static func resumePoint(size: UInt64, depth: Int, chunk: Int) -> UInt64 {
        let rewind = UInt64(depth) * UInt64(chunk)
        return size > rewind ? size - rewind : 0
    }

    private func bestEffort(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch let error where isFatalTransferError(error) {
            throw error
        } catch {}
    }

    private func push(
        handle: SFTPHandle,
        from startOffset: UInt64,
        total: UInt64,
        file: LocalFileHandle,
        io: LocalIO,
        depth: Int,
        chunk: Int,
        tracker: TransferTracker
    ) async throws {
        var nextOffset = startOffset
        try await withThrowingTaskGroup(of: UInt64.self) { group in
            var inFlight = 0
            while nextOffset < total || inFlight > 0 {
                while inFlight < depth, nextOffset < total {
                    let remaining = total - nextOffset
                    let length = remaining > UInt64(chunk) ? chunk : Int(remaining)
                    let offset = nextOffset
                    nextOffset += UInt64(length)
                    inFlight += 1
                    group.addTask {
                        let data = try await io.run { try file.read(offset: offset, length: length) }
                        guard data.count == length else {
                            throw SFTPError.unexpectedEndOfFile
                        }
                        try await self.write(handle, offset: offset, data: data)
                        return UInt64(length)
                    }
                }
                guard let written = try await group.next() else {
                    break
                }
                inFlight -= 1
                tracker.advance(bytes: written)
            }
        }
    }

    private func push(
        handle: SFTPHandle, depth: Int, chunk: Int, didWrite: (Int) -> Void, from next: (Int) async throws -> Data
    ) async throws -> UInt64 {
        var offset: UInt64 = 0
        try await withThrowingTaskGroup(of: Int.self) { group in
            var inFlight = 0
            while true {
                if inFlight == depth, let written = try await group.next() {
                    didWrite(written)
                    inFlight -= 1
                }
                let data = try await next(chunk)
                if data.isEmpty { break }
                guard data.count <= chunk else { throw SFTPError.requestTooLarge(length: data.count) }
                let position = offset
                group.addTask {
                    try await self.write(handle, offset: position, data: data)
                    return data.count
                }
                inFlight += 1
                offset += UInt64(data.count)
            }
            while let written = try await group.next() { didWrite(written) }
        }
        return offset
    }
}
