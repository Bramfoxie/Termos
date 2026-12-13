import Foundation

private struct TreeContext {
    var options: SFTPTransferOptions
    var tracker: TransferTracker
    var io = LocalIO()
    var mask: UInt32
}

extension SFTPClient {
    /// Downloads a directory tree below localURL. The server is not trusted:
    /// each remote name is checked, names that the local volume would merge
    /// are refused, and every local path is created relative to a directory
    /// descriptor without following links. A failed entry is recorded in the
    /// summary and the others go on, unless options.stopOnError is set.
    @discardableResult
    public func downloadDirectory(
        remotePath: some SFTPPathConvertible,
        to localURL: URL,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil,
        onEntry: (@Sendable (SFTPTransferEntry) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        let tracker = TransferTracker(progress: progress, onEntry: onEntry, isTreeTransfer: true)
        defer { tracker.finish() }
        let root = Self.withoutTrailingSlash(remotePath.sftpPath)
        let attributes = try await stat(root)
        guard attributes.isDirectory else {
            throw SFTPError.typeMismatch(path: root.string)
        }
        let directory: LocalDirectory
        let created: [String]
        do {
            (directory, created) = try await prepareDirectory(path: localURL.path)
        } catch SFTPError.localFailure(let path, let code) where code == ENOTDIR || code == EEXIST {
            throw SFTPError.typeMismatch(path: path)
        }
        let mask = try await LocalIO().run { try directory.creationMask() }
        let context = TreeContext(options: options, tracker: tracker, mask: mask)
        let real = options.symlinks == .follow ? ((try? await realpath(root)) ?? root) : root
        let parents = Array(created.dropLast())
        do {
            try await downloadTree(
                remote: root, into: directory, relative: "", depth: 0, ancestors: [real], context: context
            )
        } catch {
            await finishCreatedDirectories(parents, mask: mask)
            throw error
        }
        if !created.isEmpty || options.preserveAttributes {
            await applyDirectoryAttributes(
                attributes, to: directory, context: context, preserve: options.preserveAttributes
            )
        }
        await finishCreatedDirectories(parents, mask: mask)
        tracker.finishDiscovery()
        return tracker.result()
    }

    static func withoutTrailingSlash(_ path: SFTPPath) -> SFTPPath {
        var bytes = path.bytes
        while bytes.count > 1, bytes.last == 0x2F {
            bytes.removeLast()
        }
        return SFTPPath(bytes: bytes)
    }

    /// Lists the remote directory one server batch at a time, so only one
    /// batch per level of nesting is in memory. A directory that is being
    /// changed on the server while it is listed may show an entry twice or
    /// not at all.
    private func downloadTree(
        remote: SFTPPath,
        into directory: LocalDirectory,
        relative: String,
        depth: Int,
        ancestors: [SFTPPath],
        context: TreeContext
    ) async throws {
        let reader = SFTPDirectoryReader(
            client: self, path: remote, validatesNames: false,
            maximumEntries: context.options.maximumEntriesPerDirectory
        )
        let caseSensitive = directory.isCaseSensitive
        var seen = Set<Data>()
        do {
            while let batch = try await reader.nextBatch() {
                var bytes: UInt64 = 0
                var files = 0
                for entry in batch where entry.attributes.isRegularFile {
                    bytes &+= entry.attributes.size ?? 0
                    files += 1
                }
                context.tracker.discover(bytes: bytes, files: files)
                for entry in batch {
                    let display = relative.isEmpty ? entry.name.string : relative + "/" + entry.name.string
                    do {
                        guard entry.name.isSingleComponent else {
                            throw SFTPError.pathEscapesBase(path: remote.string + "/" + entry.name.string)
                        }
                        guard seen.insert(foldedLocalName(entry.name.bytes, caseSensitive: caseSensitive)).inserted else {
                            throw SFTPError.nameCollision(path: display)
                        }
                        try await downloadEntry(
                            entry, in: remote, into: directory, display: display, depth: depth,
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
        } catch {
            await reader.close()
            throw error
        }
    }

    private func downloadEntry(
        _ entry: SFTPEntry,
        in remoteDirectory: SFTPPath,
        into directory: LocalDirectory,
        display: String,
        depth: Int,
        ancestors: [SFTPPath],
        context: TreeContext
    ) async throws {
        let child = remoteDirectory.appending(entry.name)
        var attributes = entry.attributes
        if attributes.fileType == nil {
            attributes = try await lstat(child)
        }
        let options = context.options
        switch attributes.fileType {
        case .symbolicLink:
            switch options.symlinks {
            case .skip:
                context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(.symbolicLink)))
            case .recreate:
                try await recreateLink(child, in: directory, name: entry.name.bytes, display: display, context: context)
            case .follow:
                let resolved = try await stat(child)
                if resolved.isDirectory {
                    let real = try await realpath(child)
                    guard !ancestors.contains(real) else {
                        throw SFTPError.symlinkLoop(path: display)
                    }
                    try await descend(
                        child, attributes: resolved, in: directory, name: entry.name.bytes, display: display,
                        depth: depth, ancestors: ancestors + [real], context: context
                    )
                } else if resolved.isRegularFile {
                    try await downloadOne(child, size: resolved.size ?? 0, in: directory, entry: entry, display: display, context: context)
                } else {
                    context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(.specialFile)))
                }
            }
        case .directory:
            let real = options.symlinks == .follow ? ancestors[ancestors.count - 1].appending(entry.name) : child
            try await descend(
                child, attributes: attributes, in: directory, name: entry.name.bytes, display: display,
                depth: depth, ancestors: ancestors + [real], context: context
            )
        case .regularFile:
            try await downloadOne(child, size: attributes.size ?? 0, in: directory, entry: entry, display: display, context: context)
        default:
            context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(.specialFile)))
        }
    }

    private func downloadOne(
        _ child: SFTPPath,
        size: UInt64,
        in directory: LocalDirectory,
        entry: SFTPEntry,
        display: String,
        context: TreeContext
    ) async throws {
        context.tracker.fileStart(size: size)
        defer {
            context.tracker.fileEnd()
            context.tracker.fileFinished()
        }
        let outcome = try await downloadFile(
            remote: child, into: directory, name: entry.name.bytes, display: display,
            options: context.options, tracker: context.tracker, mask: context.mask
        )
        switch outcome {
        case .transferred(let bytes, _):
            context.tracker.record(SFTPTransferEntry(path: display, result: .done(bytes: bytes)))
        case .skipped(let reason):
            context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(reason)))
        }
    }

    private func descend(
        _ remote: SFTPPath,
        attributes: SFTPAttributes,
        in directory: LocalDirectory,
        name: Data,
        display: String,
        depth: Int,
        ancestors: [SFTPPath],
        context: TreeContext
    ) async throws {
        guard depth + 1 <= context.options.maximumDepth else {
            throw SFTPError.directoryTooDeep(path: display)
        }
        let io = context.io
        let created = try await io.run { () -> Bool in
            guard let existing = try directory.stat(name) else {
                try directory.makeDirectory(name, mode: 0o700)
                return true
            }
            guard existing.isDirectory else {
                throw SFTPError.typeMismatch(path: display)
            }
            return false
        }
        if created {
            context.tracker.directoryCreated()
        }
        let child = try await io.run { try directory.openDirectory(name) }
        try await downloadTree(
            remote: remote, into: child, relative: display, depth: depth + 1,
            ancestors: ancestors, context: context
        )
        if created || context.options.preserveAttributes {
            await applyDirectoryAttributes(
                attributes, to: child, context: context, preserve: context.options.preserveAttributes
            )
        }
    }

    /// Final mode of a directory this transfer made: the remote mode without
    /// the mask. The directory is 0700 until its content is complete.
    private func applyDirectoryAttributes(
        _ attributes: SFTPAttributes, to directory: LocalDirectory, context: TreeContext, preserve: Bool
    ) async {
        let permissions = (attributes.permissions ?? 0o700) & 0o777 & ~context.mask
        let modified = preserve ? attributes.modifiedAt : nil
        let accessed = attributes.accessedAt ?? modified
        _ = try? await context.io.run {
            try directory.setPermissions(permissions)
            if let modified, let accessed {
                try directory.setTimes(accessed: Int(accessed), modified: Int(modified))
            }
        }
    }

    private func recreateLink(
        _ child: SFTPPath,
        in directory: LocalDirectory,
        name: Data,
        display: String,
        context: TreeContext
    ) async throws {
        let target = try await readlink(child)
        let policy = context.options.conflict
        let outcome = try await context.io.run { () -> SFTPEntryResult in
            if let existing = try directory.stat(name) {
                if existing.isDirectory {
                    throw SFTPError.typeMismatch(path: display)
                }
                switch policy {
                case .fail:
                    throw SFTPError.conflict(path: display)
                case .skip:
                    return .skipped(.alreadyExists)
                case .overwrite, .resume:
                    break
                }
            }
            let staging = PartialName.random(for: name)
            try directory.makeSymlink(staging, target: target.bytes)
            do {
                try directory.rename(from: staging, to: name, replacing: policy == .overwrite || policy == .resume)
            } catch {
                try? directory.unlink(staging)
                throw error
            }
            return .done(bytes: 0)
        }
        context.tracker.record(SFTPTransferEntry(path: display, result: outcome))
    }
}
