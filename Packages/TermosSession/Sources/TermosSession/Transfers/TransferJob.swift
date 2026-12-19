import Darwin
import Foundation
import TermosSFTP

/// A target that exists, as the job asks the engine about it.
struct ConflictQuery: Sendable {
    var name: String
    var location: String
    var existing: TransferFileInfo
    var incoming: TransferFileInfo
    var canReplace: Bool
}

/// One run of an item over one SFTP client. A run ends with the item done, with a
/// thrown error that ends the item, or cancelled. Files that failed alone are counted in
/// the meter and the run goes on.
///
/// Every file goes to a staging name first and gets its own name only when complete, so
/// an interrupted run never leaves a file that looks finished. New targets use the
/// resume policy of TermosSFTP, so a later run continues their partial files.
struct TransferJob: Sendable {
    var client: SFTPClient
    var direction: TransferDirection
    var localURL: URL
    var remotePath: SFTPPath
    var destinationName: String
    var isDirectory: Bool
    /// Names the server account for resumable partials, "user@host:port".
    var identity: String
    var meter: TransferMeter
    var memory: TransferMemory
    var filesInParallel: Int
    var resolve: @Sendable (ConflictQuery) async throws -> TransferConflictResolution
    /// Called when the item's own target gets a free numbered name.
    var renamed: @Sendable (String) async -> Void
    /// Called once counting ended and data starts to move.
    var started: @Sendable () async -> Void

    static let maximumDepth = 128
    static let pipelineDepth = 64
    static let chunkSize = 32 * 1024

    func run() async throws {
        switch direction {
        case .upload: try await runUpload()
        case .download: try await runDownload()
        }
    }

    private func options(
        _ conflict: SFTPConflictPolicy, expecting directory: SFTPLocalDirectoryIdentity? = nil
    ) -> SFTPTransferOptions {
        SFTPTransferOptions(
            pipelineDepth: Self.pipelineDepth, chunkSize: Self.chunkSize, conflict: conflict, atomic: true,
            preserveAttributes: true, resumeIdentity: identity, expectedLocalDirectory: directory)
    }

    private static func join(_ relative: String, _ name: String) -> String {
        relative.isEmpty ? name : relative + "/" + name
    }

    private func remoteInfo(_ path: SFTPPath) async throws -> SFTPAttributes? {
        do {
            return try await client.lstat(path)
        } catch SFTPError.serverStatus(let code, _) where code == .noSuchFile {
            return nil
        }
    }

    /// Fails the item for a single file, records the entry inside a directory.
    private func entryFailed(_ relative: String, _ error: SFTPError, bytes: UInt64, topLevel: Bool) throws {
        if topLevel { throw TransferFailure.sftp(error) }
        meter.fail(relative, error, bytes: bytes)
    }

    private func runUpload() async throws {
        let source = localURL
        guard let info = LocalInfo.of(source.path, follow: true) else {
            throw TransferFailure.sftp(.localFailure(path: source.path, code: ENOENT))
        }
        switch info.kind {
        case .directory:
            let (bytes, files) = Self.countLocal(source.path, depth: 0)
            meter.setTotals(bytes: bytes, files: files)
            await started()
            guard let root = try await prepareRemoteRoot(info) else { return }
            try await withThrowingTaskGroup(of: Void.self) { group in
                var inFlight = 0
                if let folder = opened("", { try SFTPLocalDirectory(path: source.path) }) {
                    try await uploadTree(folder, to: root, relative: "", depth: 0, group: &group, inFlight: &inFlight)
                }
                try await group.waitForAll()
            }
        case .regular:
            meter.setTotals(bytes: info.size, files: 1)
            await started()
            try await uploadFile(
                .chosen(source), into: remotePath, name: destinationName, relative: "", info: info, topLevel: true)
        case .symlink, .other:
            throw TransferFailure.sftp(.unsupportedFileType(path: source.path))
        }
    }

    /// The remote directory an uploaded directory goes into, or nil when it is skipped.
    private func prepareRemoteRoot(_ info: LocalInfo) async throws -> SFTPPath? {
        if let root = memory.root { return remotePath.appending(root) }
        var name = destinationName
        if let existing = try await remoteInfo(remotePath.appending(name)) {
            let resolution = try await resolve(ConflictQuery(
                name: name, location: remotePath.string, existing: existing.transferInfo,
                incoming: info.transferInfo, canReplace: existing.isDirectory))
            switch resolution {
            case .skip:
                meter.setTotals(bytes: 0, files: 0)
                return nil
            case .keepBoth:
                name = try await TransferNames.freeRemoteName(in: remotePath, for: name, client: client)
                await renamed(name)
            case .overwrite, .resume:
                guard existing.isDirectory else {
                    throw TransferFailure.sftp(.typeMismatch(path: remotePath.appending(name).string))
                }
                memory.root = name
                return remotePath.appending(name)
            }
        }
        let root = remotePath.appending(name)
        do {
            try await client.makeDirectory(root, permissions: (info.mode & 0o777) | 0o700)
        } catch let error as SFTPError where !error.isFatalForItem {
            guard try await remoteInfo(root)?.isDirectory == true else { throw TransferFailure.sftp(error) }
        }
        memory.root = name
        return root
    }

    static func countLocal(_ path: String, depth: Int) -> (UInt64, Int) {
        guard depth < maximumDepth, let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return (0, 0)
        }
        var bytes: UInt64 = 0
        var files = 0
        for name in names {
            guard let info = LocalInfo.of(path + "/" + name) else { continue }
            switch info.kind {
            case .directory:
                let (b, f) = countLocal(path + "/" + name, depth: depth + 1)
                bytes &+= b
                files += f
            case .regular:
                bytes &+= info.size
                files += 1
            case .symlink, .other:
                files += 1
            }
        }
        return (bytes, files)
    }

    /// Runs one local operation of the walk. A failure is recorded for the directory and
    /// the walk goes on without it.
    private func opened<Value>(_ relative: String, _ operation: () throws -> Value) -> Value? {
        do {
            return try operation()
        } catch {
            meter.fail(relative, error as? SFTPError ?? .localFailure(path: relative, code: EIO), bytes: 0)
            return nil
        }
    }

    /// Lists and reads only below `directory`, which is held open: a link put in its place
    /// while the tree is being sent cannot bring in files from elsewhere.
    private func uploadTree(
        _ directory: SFTPLocalDirectory, to remote: SFTPPath, relative: String, depth: Int,
        group: inout ThrowingTaskGroup<Void, Error>, inFlight: inout Int
    ) async throws {
        guard depth < Self.maximumDepth else {
            meter.fail(relative, .directoryTooDeep(path: relative), bytes: 0)
            return
        }
        guard let names = opened(relative, directory.names) else { return }
        for name in names.sorted() {
            try Task.checkCancellation()
            let childRelative = Self.join(relative, name)
            let info: LocalInfo
            do {
                guard let entry = try directory.entry(name) else {
                    throw SFTPError.localFailure(path: directory.path + "/" + name, code: ENOENT)
                }
                info = LocalInfo(entry)
            } catch let error as SFTPError {
                meter.fail(childRelative, error, bytes: 0)
                continue
            }
            switch info.kind {
            case .directory:
                let target = remote.appending(name)
                guard try await ensureRemoteDirectory(target, relative: childRelative, mode: info.mode) else { continue }
                guard let child = opened(childRelative, { try directory.directory(name) }) else { continue }
                try await uploadTree(
                    child, to: target, relative: childRelative, depth: depth + 1, group: &group, inFlight: &inFlight)
            case .regular:
                if inFlight >= filesInParallel {
                    try await group.next()
                    inFlight -= 1
                }
                inFlight += 1
                group.addTask {
                    try await uploadFile(
                        .entry(name, in: directory), into: remote, name: name, relative: childRelative, info: info,
                        topLevel: false)
                }
            case .symlink:
                try await uploadLink(directory, into: remote, name: name, relative: childRelative)
            case .other:
                memory.complete(childRelative)
                meter.skip(bytes: 0)
            }
        }
    }

    /// True when the directory exists or was made. A link or a file in its place fails
    /// the entry: following a link could write outside the target tree.
    private func ensureRemoteDirectory(_ path: SFTPPath, relative: String, mode: UInt32) async throws -> Bool {
        if let existing = try await remoteInfo(path) {
            if existing.isDirectory { return true }
            meter.fail(relative, .typeMismatch(path: path.string), bytes: 0)
            return false
        }
        do {
            try await client.makeDirectory(path, permissions: (mode & 0o777) | 0o700)
            return true
        } catch let error as SFTPError where !error.isFatalForItem {
            if try await remoteInfo(path)?.isDirectory == true { return true }
            meter.fail(relative, error, bytes: 0)
            return false
        }
    }

    private enum UploadSource: Sendable {
        /// The file the user picked. A link is followed.
        case chosen(URL)
        /// A file found by the tree walk.
        case entry(String, in: SFTPLocalDirectory)

        var url: URL {
            switch self {
            case .chosen(let url): url
            case .entry(let name, let directory): URL(fileURLWithPath: directory.path).appendingPathComponent(name)
            }
        }
    }

    private func uploadFile(
        _ source: UploadSource, into directory: SFTPPath, name: String, relative: String, info: LocalInfo, topLevel: Bool
    ) async throws {
        let key = topLevel ? name : relative
        if memory.isCompleted(key) {
            meter.alreadyDone(bytes: info.size)
            return
        }
        meter.begin(topLevel ? name : relative)
        var target = directory.appending(name)
        var policy = SFTPConflictPolicy.resume
        if let existing = try await remoteInfo(target) {
            let earlier = PartialReference(side: .remote(directory: directory), name: target.lastComponent.bytes, recordedPath: target.bytes)
            if memory.wasInProgress(earlier), existing.isRegularFile, existing.size == info.size {
                // The drop came after the rename and before the record was removed.
                _ = try? await client.removeStaleUploadResumeRecord(localURL: source.url, to: target, resumeIdentity: identity)
                memory.end(earlier)
                memory.complete(key)
                meter.finished(bytes: info.size, moved: 0)
                meter.advance(info.size)
                return
            }
            let canReplace = !existing.isDirectory
            let resolution = try await resolve(ConflictQuery(
                name: name, location: directory.string, existing: existing.transferInfo,
                incoming: info.transferInfo, canReplace: canReplace))
            switch resolution {
            case .skip:
                memory.complete(key)
                meter.skip(bytes: info.size)
                return
            case .resume where existing.isRegularFile && existing.size == info.size:
                memory.complete(key)
                meter.skip(bytes: info.size)
                return
            case .overwrite, .resume:
                guard canReplace else {
                    try entryFailed(relative, .typeMismatch(path: target.string), bytes: info.size, topLevel: topLevel)
                    return
                }
                policy = .overwrite
            case .keepBoth:
                let free = try await TransferNames.freeRemoteName(in: directory, for: name, client: client)
                target = directory.appending(free)
                if topLevel { await renamed(free) }
            }
        }
        let partial = PartialReference(side: .remote(directory: directory), name: target.lastComponent.bytes, recordedPath: target.bytes)
        let destination = target
        let fileOptions = options(policy)
        try await move(
            relative: relative, key: key, size: info.size, partial: policy == .resume ? partial : nil, topLevel: topLevel
        ) { [client] progress in
            switch source {
            case .chosen(let url):
                try await client.upload(localURL: url, to: destination, options: fileOptions, progress: progress)
            case .entry(let name, let folder):
                try await client.upload(name, in: folder, to: destination, options: fileOptions, progress: progress)
            }
        }
    }

    private func uploadLink(
        _ folder: SFTPLocalDirectory, into directory: SFTPPath, name: String, relative: String
    ) async throws {
        if memory.isCompleted(relative) {
            meter.alreadyDone(bytes: 0)
            return
        }
        guard let destination = try? folder.linkTarget(name) else {
            meter.fail(relative, .localFailure(path: folder.path + "/" + name, code: EIO), bytes: 0)
            return
        }
        var target = directory.appending(name)
        if let existing = try await remoteInfo(target) {
            let resolution = try await resolve(ConflictQuery(
                name: name, location: directory.string, existing: existing.transferInfo,
                incoming: TransferFileInfo(size: nil, modified: nil, isDirectory: false), canReplace: !existing.isDirectory))
            switch resolution {
            case .skip:
                memory.complete(relative)
                meter.skip(bytes: 0)
                return
            case .overwrite, .resume:
                guard !existing.isDirectory else {
                    meter.fail(relative, .typeMismatch(path: target.string), bytes: 0)
                    return
                }
                do { try await client.remove(target) } catch let error as SFTPError where !error.isFatalForItem {
                    meter.fail(relative, error, bytes: 0)
                    return
                }
            case .keepBoth:
                target = directory.appending(try await TransferNames.freeRemoteName(in: directory, for: name, client: client))
            }
        }
        do {
            try await client.symlink(at: target, to: destination)
            memory.complete(relative)
            meter.finished(bytes: 0, moved: 0)
        } catch let error as SFTPError where !error.isFatalForItem {
            meter.fail(relative, error, bytes: 0)
        }
    }

    private func runDownload() async throws {
        let attributes: SFTPAttributes
        do {
            attributes = try await client.stat(remotePath)
        } catch let error as SFTPError where !error.isFatalForItem {
            throw TransferFailure.sftp(error)
        }
        if attributes.isDirectory {
            let (bytes, files) = try await countRemote(remotePath, depth: 0)
            meter.setTotals(bytes: bytes, files: files)
            await started()
            guard let (root, identity) = try await prepareLocalRoot(attributes) else { return }
            let names = NameRegistry()
            guard let folder = try? SFTPLocalDirectory(path: root), (try? folder.identity()) == identity else {
                throw TransferFailure.sftp(.typeMismatch(path: root))
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                var inFlight = 0
                try await downloadTree(
                    remotePath, to: folder, identity: identity, relative: "", depth: 0, names: names, group: &group,
                    inFlight: &inFlight)
                try await group.waitForAll()
            }
        } else if attributes.isRegularFile || attributes.fileType == nil {
            meter.setTotals(bytes: attributes.size ?? 0, files: 1)
            await started()
            try await downloadFile(
                remotePath, into: localURL.path, name: destinationName, relative: "", info: attributes, topLevel: true)
        } else {
            throw TransferFailure.sftp(.unsupportedFileType(path: remotePath.string))
        }
    }

    private func countRemote(_ path: SFTPPath, depth: Int) async throws -> (UInt64, Int) {
        guard depth < Self.maximumDepth else { return (0, 0) }
        var bytes: UInt64 = 0
        var files = 0
        var directories: [SFTPPath] = []
        do {
            for try await batch in client.directoryBatches(at: path) {
                for entry in batch where entry.name.isSingleComponent {
                    switch entry.attributes.fileType {
                    case .directory: directories.append(path.appending(entry.name))
                    case .regularFile:
                        bytes &+= entry.attributes.size ?? 0
                        files += 1
                    default: files += 1
                    }
                }
            }
        } catch let error as SFTPError where !error.isFatalForItem {
            return (bytes, files)
        }
        for directory in directories {
            let (b, f) = try await countRemote(directory, depth: depth + 1)
            bytes &+= b
            files += f
        }
        return (bytes, files)
    }

    /// The local directory a downloaded directory goes into, or nil when it is skipped. A later
    /// run continues only in the same directory: one renamed away, or replaced by a link or
    /// by another directory while the item was paused, fails the item.
    private func prepareLocalRoot(_ attributes: SFTPAttributes) async throws -> (String, SFTPLocalDirectoryIdentity)? {
        let parent = localURL.path
        if let root = memory.root {
            let path = parent + "/" + root
            guard let identity = SFTPLocalDirectoryIdentity.of(path: path), identity == memory.rootIdentity else {
                throw TransferFailure.sftp(.typeMismatch(path: path))
            }
            return (path, identity)
        }
        try createParents(parent)
        var name = destinationName
        if let existing = LocalInfo.of(parent + "/" + name) {
            let resolution = try await resolve(ConflictQuery(
                name: name, location: parent, existing: existing.transferInfo, incoming: attributes.transferInfo,
                canReplace: existing.kind == .directory))
            switch resolution {
            case .skip:
                meter.setTotals(bytes: 0, files: 0)
                return nil
            case .keepBoth:
                name = try TransferNames.freeLocalName(in: parent, for: name)
                await renamed(name)
            case .overwrite, .resume:
                guard existing.kind == .directory else {
                    throw TransferFailure.sftp(.typeMismatch(path: parent + "/" + name))
                }
                return try pinRoot(parent, name)
            }
        }
        let root = parent + "/" + name
        guard mkdir(root, 0o755) == 0 || LocalInfo.of(root)?.kind == .directory else {
            throw TransferFailure.sftp(.localFailure(path: root, code: errno))
        }
        return try pinRoot(parent, name)
    }

    private func pinRoot(_ parent: String, _ name: String) throws -> (String, SFTPLocalDirectoryIdentity) {
        let path = parent + "/" + name
        guard let identity = SFTPLocalDirectoryIdentity.of(path: path) else {
            throw TransferFailure.sftp(.typeMismatch(path: path))
        }
        memory.root = name
        memory.rootIdentity = identity
        return (path, identity)
    }

    /// Creates the parent directories of a download target the user picked.
    private func createParents(_ path: String) throws {
        if LocalInfo.of(path, follow: true)?.kind == .directory { return }
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw TransferFailure.sftp(.localFailure(path: path, code: Int32((error as NSError).code)))
        }
    }

    private func downloadTree(
        _ remote: SFTPPath, to folder: SFTPLocalDirectory, identity: SFTPLocalDirectoryIdentity, relative: String,
        depth: Int,
        names: NameRegistry, group: inout ThrowingTaskGroup<Void, Error>, inFlight: inout Int
    ) async throws {
        guard depth < Self.maximumDepth else {
            meter.fail(relative, .directoryTooDeep(path: relative), bytes: 0)
            return
        }
        let directory = folder.path
        do {
            for try await batch in client.directoryBatches(at: remote) {
                for entry in batch {
                    try Task.checkCancellation()
                    if entry.name.bytes == Data([0x2E]) || entry.name.bytes == Data([0x2E, 0x2E]) { continue }
                    let name = entry.name.string
                    let childRelative = Self.join(relative, name)
                    guard entry.name.isSingleComponent, !name.contains("/") else {
                        meter.fail(childRelative, .malformedEntry(name: name), bytes: entry.attributes.size ?? 0)
                        continue
                    }
                    guard names.claim(name, in: directory) else {
                        meter.fail(childRelative, .nameCollision(path: childRelative), bytes: entry.attributes.size ?? 0)
                        continue
                    }
                    let child = remote.appending(entry.name)
                    switch entry.attributes.fileType {
                    case .directory:
                        guard let (local, localIdentity) = ensureLocalDirectory(
                            folder, identity: identity, name: name, relative: childRelative) else { continue }
                        try await downloadTree(
                            child, to: local, identity: localIdentity, relative: childRelative, depth: depth + 1,
                            names: names, group: &group, inFlight: &inFlight)
                    case .regularFile:
                        if inFlight >= filesInParallel {
                            try await group.next()
                            inFlight -= 1
                        }
                        inFlight += 1
                        let attributes = entry.attributes
                        group.addTask {
                            try await downloadFile(
                                child, into: directory, name: name, relative: childRelative, info: attributes, topLevel: false,
                                expecting: identity)
                        }
                    case .symbolicLink:
                        try await downloadLink(child, into: folder, identity: identity, name: name, relative: childRelative)
                    default:
                        memory.complete(childRelative)
                        meter.skip(bytes: 0)
                    }
                }
            }
        } catch let error as SFTPError where !error.isFatalForItem {
            meter.fail(relative.isEmpty ? remote.string : relative, error, bytes: 0)
        }
    }

    /// True while the path the directory was opened by still leads to it. A directory that
    /// was moved away, or has a link in its place, gets no further files.
    private func isInPlace(_ folder: SFTPLocalDirectory, _ identity: SFTPLocalDirectoryIdentity) -> Bool {
        SFTPLocalDirectoryIdentity.of(path: folder.path) == identity
    }

    /// The local directory, made when missing, and its identity. Only a real directory inside
    /// the expected parent is entered: a link in its place, or a parent that was moved, could
    /// lead the download outside the target.
    private func ensureLocalDirectory(
        _ parent: SFTPLocalDirectory, identity: SFTPLocalDirectoryIdentity, name: String, relative: String
    ) -> (SFTPLocalDirectory, SFTPLocalDirectoryIdentity)? {
        let path = parent.path + "/" + name
        guard isInPlace(parent, identity) else {
            meter.fail(relative, .typeMismatch(path: parent.path), bytes: 0)
            return nil
        }
        do {
            try parent.makeDirectory(name, permissions: 0o755)
        } catch SFTPError.localFailure(_, EEXIST) {
        } catch {
            meter.fail(relative, error as? SFTPError ?? .localFailure(path: path, code: EIO), bytes: 0)
            return nil
        }
        do {
            let child = try parent.directory(name)
            return (child, try child.identity())
        } catch SFTPError.localFailure(_, let code) where code != ENOTDIR && code != ELOOP {
            meter.fail(relative, .localFailure(path: path, code: code), bytes: 0)
        } catch {
            meter.fail(relative, .typeMismatch(path: path), bytes: 0)
        }
        return nil
    }

    private func downloadFile(
        _ remote: SFTPPath, into directory: String, name: String, relative: String, info: SFTPAttributes,
        topLevel: Bool, expecting identity: SFTPLocalDirectoryIdentity? = nil
    ) async throws {
        let size = info.size ?? 0
        let key = topLevel ? name : relative
        if memory.isCompleted(key) {
            meter.alreadyDone(bytes: size)
            return
        }
        meter.begin(topLevel ? name : relative)
        var targetName = name
        var policy = SFTPConflictPolicy.resume
        if let existing = LocalInfo.of(directory + "/" + name) {
            let earlier = PartialReference(side: .local(directory: directory), name: Data(name.utf8), recordedPath: remote.bytes)
            if memory.wasInProgress(earlier), existing.kind == .regular, existing.size == size {
                memory.end(earlier)
                memory.complete(key)
                meter.finished(bytes: size, moved: 0)
                meter.advance(size)
                return
            }
            let canReplace = existing.kind != .directory
            let resolution = try await resolve(ConflictQuery(
                name: name, location: directory, existing: existing.transferInfo, incoming: info.transferInfo,
                canReplace: canReplace))
            switch resolution {
            case .skip:
                memory.complete(key)
                meter.skip(bytes: size)
                return
            case .resume where existing.kind == .regular && existing.size == size:
                memory.complete(key)
                meter.skip(bytes: size)
                return
            case .overwrite, .resume:
                guard canReplace else {
                    try entryFailed(relative, .typeMismatch(path: directory + "/" + name), bytes: size, topLevel: topLevel)
                    return
                }
                policy = .overwrite
            case .keepBoth:
                targetName = try TransferNames.freeLocalName(in: directory, for: name)
                if topLevel { await renamed(targetName) }
            }
        }
        let target = URL(fileURLWithPath: directory).appendingPathComponent(targetName)
        let partial = PartialReference(side: .local(directory: directory), name: Data(targetName.utf8), recordedPath: remote.bytes)
        let fileOptions = options(policy, expecting: identity)
        try await move(relative: relative, key: key, size: size, partial: policy == .resume ? partial : nil, topLevel: topLevel) {
            [client] progress in
            try await client.download(remotePath: remote, to: target, options: fileOptions, progress: progress)
        }
    }

    private func downloadLink(
        _ remote: SFTPPath, into folder: SFTPLocalDirectory, identity: SFTPLocalDirectoryIdentity, name: String,
        relative: String
    ) async throws {
        if memory.isCompleted(relative) {
            meter.alreadyDone(bytes: 0)
            return
        }
        let destination: SFTPPath
        do {
            destination = try await client.readlink(remote)
        } catch let error as SFTPError where !error.isFatalForItem {
            meter.fail(relative, error, bytes: 0)
            return
        }
        let directory = folder.path
        var linkName = name
        if let existing = (try? folder.entry(name)).map(LocalInfo.init) {
            let resolution = try await resolve(ConflictQuery(
                name: name, location: directory, existing: existing.transferInfo,
                incoming: TransferFileInfo(size: nil, modified: nil, isDirectory: false), canReplace: existing.kind != .directory))
            switch resolution {
            case .skip:
                memory.complete(relative)
                meter.skip(bytes: 0)
                return
            case .overwrite, .resume:
                guard existing.kind != .directory, isInPlace(folder, identity), (try? folder.removeFile(name)) != nil else {
                    meter.fail(relative, .typeMismatch(path: directory + "/" + name), bytes: 0)
                    return
                }
            case .keepBoth:
                linkName = try TransferNames.freeLocalName(in: directory, for: name)
            }
        }
        guard isInPlace(folder, identity) else {
            meter.fail(relative, .typeMismatch(path: directory), bytes: 0)
            return
        }
        do {
            try folder.makeLink(linkName, to: destination.string)
            memory.complete(relative)
            meter.finished(bytes: 0, moved: 0)
        } catch let error as SFTPError {
            meter.fail(relative, error, bytes: 0)
        }
    }

    /// Runs one TermosSFTP transfer and books its progress. A failure that ends the
    /// connection or the item is thrown with the partial kept for the next run; any
    /// other failure is recorded for the file and its partial removed.
    private func move(
        relative: String, key: String, size: UInt64, partial: PartialReference?, topLevel: Bool,
        _ body: @escaping @Sendable (AsyncStream<SFTPTransferProgress>.Continuation) async throws -> SFTPTransferOutcome
    ) async throws {
        if let partial { memory.begin(partial) }
        let (stream, continuation) = SFTPClient.makeProgressStream()
        let relay = ProgressRelay(meter: meter)
        let outcome: SFTPTransferOutcome
        do {
            async let result = body(continuation)
            for await progress in stream { relay.update(progress.completedBytes) }
            outcome = try await result
        } catch {
            relay.undo()
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            guard let failure = error as? SFTPError else { throw error }
            if failure.isFatalForItem { throw failure }
            if let partial {
                memory.end(partial)
                await removePartial(partial)
            }
            try entryFailed(topLevel ? key : relative, failure, bytes: size, topLevel: topLevel)
            return
        }
        if let partial { memory.end(partial) }
        memory.complete(key)
        relay.settle(size)
        switch outcome {
        case .transferred(let moved, _):
            meter.finished(bytes: size, moved: moved)
        case .skipped:
            meter.finished(bytes: size, moved: 0)
        }
    }

    func removePartial(_ partial: PartialReference) async {
        switch partial.side {
        case .local: PartialCleanup.removeLocal(partial, identity: identity)
        case .remote: _ = await PartialCleanup.removeRemote([partial], identity: identity, client: client)
        }
    }
}

/// Turns the running totals of one file into meter deltas and takes them back when
/// the file fails.
private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let meter: TransferMeter
    private var counted: UInt64 = 0

    init(meter: TransferMeter) { self.meter = meter }

    func update(_ completed: UInt64) {
        let delta: UInt64 = lock.withLock {
            guard completed > counted else { return 0 }
            defer { counted = completed }
            return completed - counted
        }
        if delta > 0 { meter.advance(delta) }
    }

    /// Books the file as complete at its listed size.
    func settle(_ size: UInt64) {
        let (add, remove): (UInt64, UInt64) = lock.withLock {
            defer { counted = size }
            return size >= counted ? (size - counted, 0) : (0, counted - size)
        }
        if add > 0 { meter.advance(add) }
        if remove > 0 { meter.rollback(remove) }
    }

    func undo() {
        let value = lock.withLock {
            defer { counted = 0 }
            return counted
        }
        meter.rollback(value)
    }
}

/// Names a download created in each local directory, folded the way APFS compares
/// them. A server can list "Readme" and "README"; the second must not replace or
/// enter the first.
private final class NameRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String: Set<String>] = [:]

    func claim(_ name: String, in directory: String) -> Bool {
        let key = TransferNames.folded(name)
        return lock.withLock { names[directory, default: []].insert(key).inserted }
    }
}
