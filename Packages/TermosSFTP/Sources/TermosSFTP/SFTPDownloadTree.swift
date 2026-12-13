import Foundation

private struct TreeContext {
    var options: SFTPTransferOptions
    var tracker: TransferTracker
    var io = LocalIO()
    var mask = LocalCreationMask()
}

extension SFTPClient {
    /// Downloads a directory tree below localURL. The server is not trusted:
    /// every local path is created relative to a directory descriptor without
    /// following links, and a name that resolves to a destination already used
    /// by the walk is refused, whatever the volume does with case or Unicode form.
    /// A failed entry is recorded in the summary and the others go on, unless
    /// options.stopOnError is set.
    @discardableResult
    public func downloadDirectory(
        remotePath: some SFTPPathConvertible,
        to localURL: URL,
        options: SFTPTransferOptions = SFTPTransferOptions(),
        progress: AsyncStream<SFTPTransferProgress>.Continuation? = nil,
        onEntry: (@Sendable (SFTPTransferEntry) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        _ = try options.requireResumeIdentity()
        let tracker = TransferTracker(progress: progress, onEntry: onEntry, isTreeTransfer: true)
        defer { tracker.finish() }
        let root = Self.withoutTrailingSlash(remotePath.sftpPath)
        let attributes = try await stat(root)
        guard attributes.isDirectory else {
            throw SFTPError.typeMismatch(path: root.string)
        }
        let directory: LocalDirectory
        let created: [LocalDirectory]
        do {
            (directory, created) = try await prepareDirectory(path: localURL.path)
        } catch SFTPError.localFailure(let path, let code) where code == ENOTDIR || code == EEXIST {
            throw SFTPError.typeMismatch(path: path)
        }
        let context = TreeContext(options: options, tracker: tracker)
        if !created.isEmpty {
            _ = try await context.io.run { try context.mask.resolve(in: directory) }
        }
        let real = options.symlinks == .follow ? ((try? await realpath(root)) ?? root) : root
        let rootCreated = created.last === directory
        let parents = rootCreated ? Array(created.dropLast()) : created
        do {
            try await downloadTree(
                remote: root, into: directory, relative: "", depth: 0, ancestors: [real], context: context
            )
        } catch {
            await finishCreatedDirectories(parents, mask: context.mask)
            throw error
        }
        if rootCreated || options.preserveAttributes {
            await applyDirectoryAttributes(
                attributes, to: directory, display: ".", context: context, preserve: options.preserveAttributes
            )
        }
        await finishCreatedDirectories(parents, mask: context.mask)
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
        let created = CreatedInodes()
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
                        try await downloadEntry(
                            entry, in: remote, into: directory, display: display, depth: depth,
                            ancestors: ancestors, created: created, context: context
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
        created: CreatedInodes,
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
                try await recreateLink(
                    child, in: directory, name: entry.name.bytes, display: display, created: created, context: context
                )
            case .follow:
                let resolved = try await stat(child)
                if resolved.isDirectory {
                    let real = try await realpath(child)
                    guard !ancestors.contains(real) else {
                        throw SFTPError.symlinkLoop(path: display)
                    }
                    try await descend(
                        child, attributes: resolved, in: directory, name: entry.name.bytes, display: display,
                        depth: depth, ancestors: ancestors + [real], created: created, context: context
                    )
                } else if resolved.isRegularFile {
                    context.tracker.discover(bytes: resolved.size ?? 0, files: 1)
                    try await downloadOne(
                        child, size: resolved.size ?? 0, in: directory, entry: entry, display: display,
                        created: created, context: context
                    )
                } else {
                    context.tracker.record(SFTPTransferEntry(path: display, result: .skipped(.specialFile)))
                }
            }
        case .directory:
            let real = options.symlinks == .follow ? ancestors[ancestors.count - 1].appending(entry.name) : child
            try await descend(
                child, attributes: attributes, in: directory, name: entry.name.bytes, display: display,
                depth: depth, ancestors: ancestors + [real], created: created, context: context
            )
        case .regularFile:
            try await downloadOne(
                child, size: attributes.size ?? 0, in: directory, entry: entry, display: display,
                created: created, context: context
            )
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
        created: CreatedInodes,
        context: TreeContext
    ) async throws {
        context.tracker.fileStart(size: size)
        defer {
            context.tracker.fileEnd()
            context.tracker.fileFinished()
        }
        let outcome = try await downloadFile(
            remote: child, into: directory, name: entry.name.bytes, display: display,
            options: context.options, tracker: context.tracker, mask: context.mask, created: created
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

    private func descend(
        _ remote: SFTPPath,
        attributes: SFTPAttributes,
        in directory: LocalDirectory,
        name: Data,
        display: String,
        depth: Int,
        ancestors: [SFTPPath],
        created siblings: CreatedInodes,
        context: TreeContext
    ) async throws {
        guard depth + 1 <= context.options.maximumDepth else {
            throw SFTPError.directoryTooDeep(path: display)
        }
        let io = context.io
        let (child, created) = try await io.run { () -> (LocalDirectory, Bool) in
            var existing = try directory.stat(name)
            if existing == nil {
                _ = try context.mask.resolve(in: directory)
                do {
                    try directory.makeDirectory(name, mode: 0o700)
                } catch SFTPError.localFailure(let path, EEXIST) {
                    guard let current = try directory.stat(name) else {
                        throw localFailure(path, EEXIST)
                    }
                    existing = current
                }
            }
            if let existing {
                if siblings.contains(existing.id) {
                    throw SFTPError.nameCollision(path: display)
                }
                guard existing.isDirectory else {
                    throw SFTPError.typeMismatch(path: display)
                }
            }
            let child = try directory.openDirectory(name)
            guard try siblings.insert(child.stat().id) else {
                throw SFTPError.nameCollision(path: display)
            }
            return (child, existing == nil)
        }
        if created {
            context.tracker.directoryCreated()
        }
        try await downloadTree(
            remote: remote, into: child, relative: display, depth: depth + 1,
            ancestors: ancestors, context: context
        )
        if created || context.options.preserveAttributes {
            await applyDirectoryAttributes(
                attributes, to: child, display: display, context: context,
                preserve: context.options.preserveAttributes
            )
        }
    }

    /// Final mode of a directory this transfer made: the remote mode without
    /// the mask. The directory is 0700 until its content is complete.
    private func applyDirectoryAttributes(
        _ attributes: SFTPAttributes, to directory: LocalDirectory, display: String, context: TreeContext,
        preserve: Bool
    ) async {
        let mode = (attributes.permissions ?? 0o700) & 0o777
        let modified = preserve ? attributes.modifiedAt : nil
        let accessed = attributes.accessedAt ?? modified
        do {
            try await context.io.run {
                let permissions: UInt32
                if let mask = context.mask.value {
                    permissions = mode & ~mask
                } else {
                    permissions = try mode & directory.stat().mode
                }
                try directory.setPermissions(permissions)
                if let modified, let accessed {
                    try directory.setTimes(accessed: Int(accessed), modified: Int(modified))
                }
            }
        } catch let error as SFTPError {
            context.tracker.warn(display, error)
        } catch {}
    }

    private func recreateLink(
        _ child: SFTPPath,
        in directory: LocalDirectory,
        name: Data,
        display: String,
        created: CreatedInodes,
        context: TreeContext
    ) async throws {
        let target = try await readlink(child)
        let policy = context.options.conflict
        let outcome = try await context.io.run { () -> SFTPEntryResult in
            if let existing = try directory.stat(name) {
                if created.contains(existing.id) {
                    throw SFTPError.nameCollision(path: display)
                }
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
                if let current = try directory.stat(name), created.contains(current.id) {
                    throw SFTPError.nameCollision(path: display)
                }
                try directory.rename(from: staging, to: name, replacing: policy == .overwrite || policy == .resume)
                if let made = try directory.stat(name) {
                    created.insert(made.id)
                }
            } catch {
                try? directory.unlink(staging)
                throw error
            }
            return .done(bytes: 0)
        }
        context.tracker.discover(bytes: 0, files: 1)
        context.tracker.record(SFTPTransferEntry(path: display, result: outcome))
        context.tracker.fileFinished()
    }
}
