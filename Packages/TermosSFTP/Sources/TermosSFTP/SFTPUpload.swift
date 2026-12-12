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

    func uploadFile(
        from directory: LocalDirectory,
        name: Data,
        followLinks: Bool,
        to remote: SFTPPath,
        display: String,
        options: SFTPTransferOptions,
        tracker: TransferTracker
    ) async throws -> SFTPTransferOutcome {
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

        let existing = try await lstatIfPresent(remote)
        if let existing {
            if existing.isDirectory {
                throw SFTPError.typeMismatch(path: remote.string)
            }
            switch options.conflict {
            case .fail:
                throw SFTPError.conflict(path: remote.string)
            case .skip:
                return .skipped(.alreadyExists)
            case .overwrite, .resume:
                break
            }
        }
        if !tracker.isTreeTransfer {
            tracker.discover(bytes: local.size, files: 1)
        }
        tracker.begin(display)

        let limits = await transferLimits()
        let chunk = effectiveChunk(options, limits: limits, writing: true)
        let depth = options.pipelineDepth
        let resuming = options.conflict == .resume
        let directoryPath = remote.parent
        let remoteName = remote.lastComponent.bytes
        let partialName: Data
        if !options.atomic {
            partialName = remoteName
        } else if resuming {
            partialName = PartialName.deterministic(
                for: remoteName, source: remote.bytes, size: local.size, modified: clampedProtocolTime(local.modifiedAt)
            )
        } else {
            partialName = PartialName.random(for: remoteName)
        }
        let target = options.atomic ? directoryPath.appending(SFTPPath(bytes: partialName)) : remote

        var startOffset: UInt64 = 0
        var flags: SFTPOpenFlags = [.write, .create, .exclusive]
        var createdNew = true
        if resuming, let existing {
            guard existing.isRegularFile, let size = existing.size else {
                throw SFTPError.conflict(path: remote.string)
            }
            if size == local.size {
                tracker.advance(bytes: local.size)
                return .skipped(.alreadyComplete)
            }
            guard !options.atomic, size < local.size else {
                throw SFTPError.conflict(path: remote.string)
            }
            startOffset = Self.resumePoint(size: size, depth: depth, chunk: chunk)
            flags = [.write]
            createdNew = false
        } else if resuming, options.atomic {
            if let partial = try await lstatIfPresent(target) {
                if partial.isRegularFile, let size = partial.size, size <= local.size {
                    startOffset = Self.resumePoint(size: size, depth: depth, chunk: chunk)
                    flags = [.write]
                } else {
                    try await remove(target)
                }
            }
        } else if !options.atomic, existing != nil {
            flags = [.write, .truncate]
            createdNew = false
        }

        var openAttributes = SFTPAttributes()
        openAttributes.permissions = local.mode & (options.preserveAttributes ? 0o777 : 0o666)
        let handle = try await open(target, flags: flags, attributes: openAttributes)
        let keepsPartial = resuming
        var attributeError: SFTPError?
        do {
            tracker.advance(bytes: startOffset)
            try await push(
                handle: handle, from: startOffset, total: local.size, file: file, io: io,
                depth: depth, chunk: chunk, tracker: tracker
            )
            if serverExtensions.keys.contains("fsync@openssh.com") {
                try await bestEffort { try await self.fsync(handle) }
            }
            let written = try await fstat(handle).size
            if let written, written != local.size {
                throw SFTPError.unexpectedEndOfFile
            }
            if options.preserveAttributes {
                var attributes = SFTPAttributes()
                attributes.permissions = local.mode & 0o777
                attributes.accessedAt = clampedProtocolTime(local.accessedAt)
                attributes.modifiedAt = clampedProtocolTime(local.modifiedAt)
                do {
                    try await setStat(handle, attributes: attributes)
                } catch let error as SFTPError where !isFatalTransferError(error) {
                    attributeError = error
                }
            }
            try await closeHandle(handle)
        } catch {
            await closeQuietly(handle)
            if !keepsPartial, createdNew || options.atomic {
                await removeQuietly(target)
            }
            throw error
        }
        if options.atomic {
            do {
                try await finishUpload(from: target, to: remote, replacing: options.conflict == .overwrite)
            } catch {
                if !keepsPartial {
                    await removeQuietly(target)
                }
                throw error
            }
        }
        return .transferred(bytes: local.size - startOffset, attributeError: attributeError)
    }

    private func finishUpload(from temporary: SFTPPath, to remote: SFTPPath, replacing: Bool) async throws {
        if replacing {
            if serverExtensions.keys.contains("posix-rename@openssh.com") {
                try await rename(temporary, to: remote)
            } else {
                if (try await lstatIfPresent(remote)) != nil {
                    try await remove(remote)
                }
                try await renameWithoutReplacing(temporary, to: remote)
            }
            return
        }
        do {
            try await renameWithoutReplacing(temporary, to: remote)
        } catch SFTPError.serverStatus(let code, _) where code == .failure {
            if (try? await lstatIfPresent(remote)) != nil {
                throw SFTPError.conflict(path: remote.string)
            }
            throw SFTPError.serverStatus(code: code, message: "")
        }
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
}
