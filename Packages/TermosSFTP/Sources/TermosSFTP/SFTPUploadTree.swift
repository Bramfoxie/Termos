import Foundation

private struct TreeContext {
    var options: SFTPTransferOptions
    var tracker: TransferTracker
    var io = LocalIO()
}

extension SFTPClient {
    /// Uploads a directory tree below remotePath. Local paths are opened
    /// relative to a directory descriptor without following links unless
    /// options.symlinks is follow, and anything that is not a regular file or
    /// directory fails its entry with a typed error. A failed entry is
    /// recorded in the summary and the others go on, unless
    /// options.stopOnError is set.
    @discardableResult
    public func uploadDirectory(
        localURL: URL,
        to remotePath: some SFTPPathConvertible,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil,
        onEntry: (@Sendable (SFTPTransferEntry) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        _ = try options.requireResumeIdentity()
        let tracker = TransferTracker(progress: progress, onEntry: onEntry, isTreeTransfer: true)
        defer { tracker.finish() }
        let context = TreeContext(options: options, tracker: tracker)
        let root = Self.withoutTrailingSlash(remotePath.sftpPath)
        let directory: LocalDirectory
        do {
            directory = try await context.io.run { try LocalDirectory.open(path: localURL.path) }
        } catch SFTPError.localFailure(let path, let code) where code == ENOTDIR {
            throw SFTPError.typeMismatch(path: path)
        }
        let info = try await context.io.run { try directory.stat() }
        if try await ensureRemoteDirectory(root, mode: info.mode, followLink: true) {
            tracker.directoryCreated()
        }
        try await uploadTree(
            from: directory, to: root, relative: "", depth: 0, ancestors: [info.id], context: context
        )
        if options.preserveAttributes {
            try await applyRemoteDirectoryAttributes(info, to: root, display: ".", tracker: tracker)
        }
        tracker.finishDiscovery()
        return tracker.result()
    }

    /// True when the directory was created. An existing directory is kept and
    /// anything else at the path is a type mismatch, including a link unless
    /// followLink is set, because a link could lead out of the target tree.
    private func ensureRemoteDirectory(_ path: SFTPPath, mode: UInt32, followLink: Bool) async throws -> Bool {
        do {
            try await makeDirectory(path, permissions: (mode & 0o777) | 0o700)
            return true
        } catch let failure as SFTPError where !isFatalTransferError(failure) {
            let existing: SFTPAttributes
            do {
                existing = try await lstat(path)
            } catch {
                throw isFatalTransferError(error) ? error : failure
            }
            if existing.isSymbolicLink, followLink {
                let target: SFTPAttributes
                do {
                    target = try await stat(path)
                } catch {
                    throw isFatalTransferError(error) ? error : failure
                }
                guard target.isDirectory else {
                    throw SFTPError.typeMismatch(path: path.string)
                }
                return false
            }
            guard existing.isDirectory else {
                throw SFTPError.typeMismatch(path: path.string)
            }
            return false
        }
    }

    private func applyRemoteDirectoryAttributes(
        _ info: LocalStat, to path: SFTPPath, display: String, tracker: TransferTracker
    ) async throws {
        var attributes = SFTPAttributes()
        attributes.permissions = info.mode & 0o777
        attributes.accessedAt = clampedProtocolTime(info.accessedAt)
        attributes.modifiedAt = clampedProtocolTime(info.modifiedAt)
        do {
            try await setStat(path, attributes: attributes)
        } catch let error as SFTPError where !isFatalTransferError(error) {
            tracker.warn(display, error)
        }
    }

    private func uploadTree(
        from directory: LocalDirectory,
        to remote: SFTPPath,
        relative: String,
        depth: Int,
        ancestors: [LocalFileID],
        context: TreeContext
    ) async throws {
        let io = context.io
        let reader = try await io.run { try directory.nameReader() }
        let limit = context.options.maximumEntriesPerDirectory
        var seen = 0
        defer { reader.close() }
        while let names = try await io.run({ try reader.nextBatch(limit: Self.localBatchSize) }) {
            seen += names.count
            guard seen <= limit else {
                throw SFTPError.directoryTooLarge(path: relative.isEmpty ? directory.path : relative)
            }
            var bytes: UInt64 = 0
            var files = 0
            for name in names {
                if let info = try? await io.run({ try directory.stat(name) }), info.isRegularFile {
                    bytes &+= info.size
                    files += 1
                }
            }
            context.tracker.discover(bytes: bytes, files: files)
            for name in names {
                let display = relative.isEmpty ? String(decoding: name, as: UTF8.self) : relative + "/" + String(decoding: name, as: UTF8.self)
                do {
                    try await uploadEntry(
                        name, from: directory, to: remote, display: display, depth: depth,
                        ancestors: ancestors, context: context
                    )
                } catch {
                    guard !isFatalTransferError(error), let failure = error as? SFTPError else {
                        throw error
                    }
                    context.tracker.record(SFTPTransferEntry(path: display, result: .failed(failure)))
                    if context.options.stopOnError {
                        throw error
                    }
                }
            }
        }
    }

    private static var localBatchSize: Int { 256 }

    private func uploadEntry(
        _ name: Data,
        from directory: LocalDirectory,
        to remoteDirectory: SFTPPath,
        display: String,
        depth: Int,
        ancestors: [LocalFileID],
        context: TreeContext
    ) async throws {
        let io = context.io
        guard let info = try await io.run({ try directory.stat(name) }) else {
            throw localFailure(display, ENOENT)
        }
        let child = remoteDirectory.appending(SFTPPath(bytes: name))
        if info.isDirectory {
            try await uploadSubdirectory(
                name, info: info, from: directory, to: child, display: display, depth: depth,
                ancestors: ancestors, followLink: false, context: context
            )
        } else if info.isRegularFile {
            try await uploadOne(name, size: info.size, followLinks: false, from: directory, to: child, display: display, context: context)
        } else if info.isSymbolicLink {
            switch context.options.symlinks {
            case .skip:
                context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(.symbolicLink)))
            case .recreate:
                try await recreateRemoteLink(name, from: directory, at: child, display: display, context: context)
            case .follow:
                guard let resolved = try await io.run({ try directory.stat(name, followLinks: true) }) else {
                    throw localFailure(display, ENOENT)
                }
                if resolved.isDirectory {
                    guard !ancestors.contains(resolved.id) else {
                        throw SFTPError.symlinkLoop(path: display)
                    }
                    try await uploadSubdirectory(
                        name, info: resolved, from: directory, to: child, display: display, depth: depth,
                        ancestors: ancestors, followLink: true, context: context
                    )
                } else if resolved.isRegularFile {
                    context.tracker.discover(bytes: resolved.size, files: 1)
                    try await uploadOne(name, size: resolved.size, followLinks: true, from: directory, to: child, display: display, context: context)
                } else {
                    throw SFTPError.unsupportedFileType(path: display)
                }
            }
        } else {
            throw SFTPError.unsupportedFileType(path: display)
        }
    }

    private func uploadOne(
        _ name: Data,
        size: UInt64,
        followLinks: Bool,
        from directory: LocalDirectory,
        to child: SFTPPath,
        display: String,
        context: TreeContext
    ) async throws {
        context.tracker.fileStart(size: size)
        defer {
            context.tracker.fileEnd()
            context.tracker.fileFinished()
        }
        let outcome = try await uploadFile(
            from: directory, name: name, followLinks: followLinks, to: child, display: display,
            options: context.options, tracker: context.tracker,
            refusesRemoteLinks: context.options.symlinks != .follow
        )
        switch outcome {
        case .transferred(let bytes, let attributeError):
            if let attributeError {
                context.tracker.warn(display, attributeError)
            }
            context.tracker.record(SFTPTransferEntry(path: display, result: .done(bytes: bytes)))
        case .skipped(let reason):
            context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(reason)))
        }
    }

    private func uploadSubdirectory(
        _ name: Data,
        info: LocalStat,
        from directory: LocalDirectory,
        to child: SFTPPath,
        display: String,
        depth: Int,
        ancestors: [LocalFileID],
        followLink: Bool,
        context: TreeContext
    ) async throws {
        guard depth + 1 <= context.options.maximumDepth else {
            throw SFTPError.directoryTooDeep(path: display)
        }
        let local = try await context.io.run { try directory.openDirectory(name, followLinks: followLink) }
        if try await ensureRemoteDirectory(child, mode: info.mode, followLink: context.options.symlinks == .follow) {
            context.tracker.directoryCreated()
        }
        try await uploadTree(
            from: local, to: child, relative: display, depth: depth + 1,
            ancestors: ancestors + [info.id], context: context
        )
        if context.options.preserveAttributes {
            try await applyRemoteDirectoryAttributes(info, to: child, display: display, tracker: context.tracker)
        }
    }

    private func recreateRemoteLink(
        _ name: Data,
        from directory: LocalDirectory,
        at child: SFTPPath,
        display: String,
        context: TreeContext
    ) async throws {
        let target = try await context.io.run { try directory.readLink(name) }
        if let existing = try await lstatIfPresent(child) {
            if existing.isDirectory {
                throw SFTPError.typeMismatch(path: child.string)
            }
            switch context.options.conflict {
            case .fail:
                throw SFTPError.conflict(path: child.string)
            case .skip:
                context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(.alreadyExists)))
                return
            case .overwrite, .resume:
                break
            }
        }
        let staging = child.parent.appending(SFTPPath(bytes: PartialName.random(for: child.lastComponent.bytes)))
        try Task.checkCancellation()
        try checked(
            try await exchange(type: .symlink, cancellable: false) { writer in
                writer.writePath(SFTPPath(bytes: target))
                writer.writePath(staging)
            }
        )
        do {
            let policy = context.options.conflict
            try await publishRemoteFile(from: staging, to: child, replacing: policy == .overwrite || policy == .resume)
        } catch {
            await removeQuietly(staging)
            throw error
        }
        context.tracker.discover(bytes: 0, files: 1)
        context.tracker.record(SFTPTransferEntry(path: display, result: .done(bytes: 0)))
        context.tracker.fileFinished()
    }
}
