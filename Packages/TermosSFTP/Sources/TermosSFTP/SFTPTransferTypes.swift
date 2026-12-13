import Foundation

/// What a transfer does when the target already exists. A directory is
/// never replaced by a file and a file is never replaced by a directory,
/// whatever the policy: that is always an error for the entry.
public enum SFTPConflictPolicy: Sendable, Equatable {
    /// Fail the entry with SFTPError.conflict. Nothing is touched.
    case fail
    /// Replace an existing file or link. With atomic transfers the old
    /// content stays in place until the new content is complete.
    case overwrite
    /// Leave the existing item and report the entry as skipped.
    case skip
    /// Continue an interrupted transfer from the partial file this package
    /// left for the same source. Needs options.resumeIdentity. The partial is
    /// held exclusively. An upload continues from the first unverified byte.
    /// A download checks the last megabyte and starts over if it differs.
    /// An existing target is a conflict whatever its size.
    case resume
}

/// How recursive transfers treat symbolic links.
public enum SFTPSymlinkPolicy: Sendable, Equatable {
    /// Leave links out and report them as skipped.
    case skip
    /// Create a link with the same target text. The target is not checked.
    case recreate
    /// Transfer what the link points to. Loops are detected.
    case follow
}

public enum SFTPSkipReason: Sendable, Equatable {
    case alreadyExists
    case symbolicLink
    case specialFile
}

/// Options for download, upload and the recursive variants. The values are
/// fixed when the options are created, and out-of-range numbers are
/// brought into range there.
public struct SFTPTransferOptions: Sendable {
    /// Read or write requests in flight for one file, 1 to 256. The default
    /// of 64 with 32 KiB chunks matches OpenSSH sftp and keeps a 100 ms link
    /// busy at about 20 MB/s.
    public let pipelineDepth: Int
    /// Bytes per request. Limited to what the server accepts.
    public let chunkSize: Int
    public let conflict: SFTPConflictPolicy
    /// Write to a temporary file next to the target and rename it when the
    /// content is complete. A failed transfer leaves the old target alone.
    /// Downloads replace an existing local file this way even when atomic is
    /// false, so the old file and its hard links are never written to.
    public let atomic: Bool
    /// Copy the modification time. Permissions are always set when a file
    /// is complete, to the remote mode without the bits the local umask
    /// removes, and a download keeps its content private (0600 files, 0700
    /// directories) until then. Failing to set them is reported in the
    /// outcome and does not fail the transfer.
    public let preserveAttributes: Bool
    /// Applies to recursive transfers.
    public let symlinks: SFTPSymlinkPolicy
    /// Stop a recursive transfer at the first failed entry instead of going
    /// on with the others.
    public let stopOnError: Bool
    /// Directories nested deeper than this fail the entry.
    public let maximumDepth: Int
    /// A remote directory that lists more entries than this fails with
    /// directoryTooLarge, so a server that never ends a listing cannot keep
    /// a recursive transfer busy for ever.
    public let maximumEntriesPerDirectory: Int
    /// Names the server and account a resumed source belongs to, for example
    /// "user@host:22". Required for the resume policy. A partial file is only
    /// continued for the same identity, path, size and modification time.
    public let resumeIdentity: String?
    /// Also flush download data to the drive and synchronize resume records and parent directories.
    public let fullDurability: Bool
    /// A download fails before it touches the target unless the target's parent directory is
    /// this one, wherever the path now leads.
    public let expectedLocalDirectory: SFTPLocalDirectoryIdentity?

    public init(
        pipelineDepth: Int = 64,
        chunkSize: Int = 32 * 1024,
        conflict: SFTPConflictPolicy = .fail,
        atomic: Bool = true,
        preserveAttributes: Bool = false,
        symlinks: SFTPSymlinkPolicy = .skip,
        stopOnError: Bool = false,
        maximumDepth: Int = 128,
        maximumEntriesPerDirectory: Int = 1_000_000,
        resumeIdentity: String? = nil
    ) {
        self.init(
            pipelineDepth: pipelineDepth, chunkSize: chunkSize, conflict: conflict, atomic: atomic,
            preserveAttributes: preserveAttributes, symlinks: symlinks, stopOnError: stopOnError,
            maximumDepth: maximumDepth, maximumEntriesPerDirectory: maximumEntriesPerDirectory,
            resumeIdentity: resumeIdentity, fullDurability: false
        )
    }

    public init(
        pipelineDepth: Int = 64,
        chunkSize: Int = 32 * 1024,
        conflict: SFTPConflictPolicy = .fail,
        atomic: Bool = true,
        preserveAttributes: Bool = false,
        symlinks: SFTPSymlinkPolicy = .skip,
        stopOnError: Bool = false,
        maximumDepth: Int = 128,
        maximumEntriesPerDirectory: Int = 1_000_000,
        resumeIdentity: String? = nil,
        fullDurability: Bool
    ) {
        self.init(
            pipelineDepth: pipelineDepth, chunkSize: chunkSize, conflict: conflict, atomic: atomic,
            preserveAttributes: preserveAttributes, symlinks: symlinks, stopOnError: stopOnError,
            maximumDepth: maximumDepth, maximumEntriesPerDirectory: maximumEntriesPerDirectory,
            resumeIdentity: resumeIdentity, fullDurability: fullDurability, expectedLocalDirectory: nil
        )
    }

    public init(
        pipelineDepth: Int = 64,
        chunkSize: Int = 32 * 1024,
        conflict: SFTPConflictPolicy = .fail,
        atomic: Bool = true,
        preserveAttributes: Bool = false,
        symlinks: SFTPSymlinkPolicy = .skip,
        stopOnError: Bool = false,
        maximumDepth: Int = 128,
        maximumEntriesPerDirectory: Int = 1_000_000,
        resumeIdentity: String? = nil,
        fullDurability: Bool = false,
        expectedLocalDirectory: SFTPLocalDirectoryIdentity?
    ) {
        self.expectedLocalDirectory = expectedLocalDirectory
        self.pipelineDepth = min(256, max(1, pipelineDepth))
        self.chunkSize = max(1, chunkSize)
        self.conflict = conflict
        self.atomic = atomic
        self.preserveAttributes = preserveAttributes
        self.symlinks = symlinks
        self.stopOnError = stopOnError
        self.maximumDepth = max(1, maximumDepth)
        self.maximumEntriesPerDirectory = max(1, maximumEntriesPerDirectory)
        self.resumeIdentity = resumeIdentity
        self.fullDurability = fullDurability
    }
}

/// A local directory by device and inode, which a rename or a link in its path cannot fake.
public struct SFTPLocalDirectoryIdentity: Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    /// The directory at `path`, or nil when the last component is missing or is not a real
    /// directory. A link in the last component is not followed.
    public static func of(path: String) -> SFTPLocalDirectoryIdentity? {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return SFTPLocalDirectoryIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }
}

/// Progress of one transfer call, a single file or a whole tree.
public struct SFTPTransferProgress: Sendable, Equatable {
    /// Bytes processed so far, including a resumed prefix and files that
    /// were skipped.
    public var completedBytes: UInt64
    /// Bytes known so far. For a tree this grows while it is being listed
    /// until isTotalFinal is true.
    public var totalBytes: UInt64?
    public var completedFiles: Int
    public var totalFiles: Int?
    public var isTotalFinal: Bool
    /// The file in progress, relative to the transfer root for a tree.
    public var currentPath: String?

    public init(
        completedBytes: UInt64, totalBytes: UInt64?, completedFiles: Int = 0, totalFiles: Int? = nil,
        isTotalFinal: Bool = false, currentPath: String? = nil
    ) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.isTotalFinal = isTotalFinal
        self.currentPath = currentPath
    }
}

public enum SFTPTransferOutcome: Sendable, Equatable {
    /// bytes counts what moved in this call. attributeError is set when the
    /// final permissions, or the times that were asked for, could not be
    /// applied.
    case transferred(bytes: UInt64, attributeError: SFTPError?)
    case skipped(SFTPSkipReason)
}

public enum SFTPEntryResult: Sendable, Equatable {
    case done(bytes: UInt64)
    case skipped(SFTPSkipReason)
    case failed(SFTPError)
}

public struct SFTPTransferEntry: Sendable, Equatable {
    /// Relative to the transfer root, for display. Names that are not UTF-8
    /// show replacement characters.
    public var path: String
    public var result: SFTPEntryResult

    public init(path: String, result: SFTPEntryResult) {
        self.path = path
        self.result = result
    }
}

/// A transfer that finished but could not set the attributes it was asked to
/// set, such as permissions or times, on the path.
public struct SFTPTransferWarning: Sendable, Equatable {
    public var path: String
    public var error: SFTPError

    public init(path: String, error: SFTPError) {
        self.path = path
        self.error = error
    }
}

/// Result of a recursive transfer. Entries that finished normally are
/// counted, those that were skipped or failed are listed. A list keeps the
/// first retainedEntryLimit entries, so a huge tree cannot make the summary
/// huge, and skippedCount, failedCount and warningCount have the totals.
public struct SFTPTransferSummary: Sendable, Equatable {
    public static let retainedEntryLimit = 1000

    public var transferredFiles = 0
    public var transferredBytes: UInt64 = 0
    public var createdDirectories = 0
    public var skipped: [SFTPTransferEntry] = []
    public var failed: [SFTPTransferEntry] = []
    public var skippedCount = 0
    public var failedCount = 0
    /// Attributes that could not be set on a file or directory that was
    /// otherwise transferred. They do not make the summary incomplete.
    public var warnings: [SFTPTransferWarning] = []
    public var warningCount = 0

    public init() {}

    public var isComplete: Bool {
        failedCount == 0
    }
}

/// Errors that end a whole recursive transfer instead of one entry.
func isFatalTransferError(_ error: Error) -> Bool {
    if error is CancellationError {
        return true
    }
    guard let error = error as? SFTPError else {
        return true
    }
    switch error {
    case .connectionLost, .closed, .timedOut, .notStarted, .packetTooLarge, .cancelledAfterSend:
        return true
    default:
        return false
    }
}

/// Counts and reports progress for one public transfer call.
final class TransferTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let progress: AsyncStream<SFTPTransferProgress>.Continuation?
    private let onEntry: (@Sendable (SFTPTransferEntry) -> Void)?
    private var completedBytes: UInt64 = 0
    private var totalBytes: UInt64 = 0
    private var completedFiles = 0
    private var totalFiles = 0
    private var isFinal = false
    private var current: String?
    private var fileBase: UInt64 = 0
    private var fileSize: UInt64 = 0
    private var summary = SFTPTransferSummary()
    /// True for recursive transfers, which count discovered entries and
    /// finished files themselves.
    let isTreeTransfer: Bool

    init(
        progress: AsyncStream<SFTPTransferProgress>.Continuation?,
        onEntry: (@Sendable (SFTPTransferEntry) -> Void)? = nil,
        isTreeTransfer: Bool = false
    ) {
        self.progress = progress
        self.onEntry = onEntry
        self.isTreeTransfer = isTreeTransfer
    }

    /// The totals never fall below what is done, so a file that grew after it
    /// was listed or a link resolved late cannot make progress run past 100%.
    private func snapshot() -> SFTPTransferProgress {
        SFTPTransferProgress(
            completedBytes: completedBytes, totalBytes: max(totalBytes, completedBytes),
            completedFiles: completedFiles, totalFiles: max(totalFiles, completedFiles),
            isTotalFinal: isFinal, currentPath: current
        )
    }

    private func publish(_ value: SFTPTransferProgress) {
        progress?.yield(value)
    }

    func discover(bytes: UInt64, files: Int) {
        let value = lock.withLock {
            totalBytes &+= bytes
            totalFiles += files
            return snapshot()
        }
        publish(value)
    }

    func finishDiscovery() {
        let value = lock.withLock {
            isFinal = true
            return snapshot()
        }
        publish(value)
    }

    func begin(_ path: String) {
        lock.withLock { current = path }
    }

    func advance(bytes: UInt64) {
        let value = lock.withLock {
            completedBytes &+= bytes
            return snapshot()
        }
        publish(value)
    }

    /// Marks the start of a file inside a tree, so that a skipped or failed
    /// file still counts its bytes as processed.
    func fileStart(size: UInt64) {
        lock.withLock {
            fileBase = completedBytes
            fileSize = size
        }
    }

    func fileEnd() {
        let value = lock.withLock {
            completedBytes = max(completedBytes, fileBase &+ fileSize)
            return snapshot()
        }
        publish(value)
    }

    func fileFinished() {
        let value = lock.withLock {
            completedFiles += 1
            return snapshot()
        }
        publish(value)
    }

    func warn(_ path: String, _ error: SFTPError) {
        lock.withLock {
            summary.warningCount += 1
            if summary.warnings.count < SFTPTransferSummary.retainedEntryLimit {
                summary.warnings.append(SFTPTransferWarning(path: path, error: error))
            }
        }
    }

    func directoryCreated() {
        lock.withLock { summary.createdDirectories += 1 }
    }

    func record(_ entry: SFTPTransferEntry) {
        lock.withLock {
            switch entry.result {
            case .done(let bytes):
                summary.transferredFiles += 1
                summary.transferredBytes &+= bytes
            case .skipped:
                summary.skippedCount += 1
                if summary.skipped.count < SFTPTransferSummary.retainedEntryLimit {
                    summary.skipped.append(entry)
                }
            case .failed:
                summary.failedCount += 1
                if summary.failed.count < SFTPTransferSummary.retainedEntryLimit {
                    summary.failed.append(entry)
                }
            }
        }
        onEntry?(entry)
    }

    func result() -> SFTPTransferSummary {
        lock.withLock { summary }
    }

    /// Ends the stream. Called once by the public entry point.
    func finish() {
        let value = lock.withLock { snapshot() }
        publish(value)
        progress?.finish()
    }
}
