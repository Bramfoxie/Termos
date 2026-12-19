import Foundation
import Observation
import TermosSFTP

/// One upload or download: a file or a directory with everything below it.
@MainActor
@Observable
public final class TransferItem: Identifiable {
    public nonisolated let id: UUID
    /// Items queued by one drop or one panel share a batch, so "apply to all" covers them.
    public let batchID: UUID
    public let target: ConnectTarget
    public let direction: TransferDirection
    /// The local file or directory: the source of an upload, the parent of a download.
    public let localURL: URL
    /// The remote file or directory of a download, the remote parent of an upload.
    public let remotePath: SFTPPath
    public let isDirectory: Bool
    public let policy: TransferConflictPolicy
    public let createdAt: Date
    /// Set for a transfer another part of the app runs, such as one an agent asked for.
    public let requester: TransferRequester?
    /// False when the content of a tracked transfer is not a file on this Mac.
    public let hasLocalFile: Bool

    /// The name the item has at its destination. Keep both changes it to a free name.
    public internal(set) var destinationName: String
    public internal(set) var state: TransferState = .queued {
        didSet {
            measure(from: oldValue)
            stateChanged?()
        }
    }
    @ObservationIgnored var stateChanged: (@MainActor () -> Void)?
    /// Time spent in the running state before `runningSince`.
    private var runningTime: Duration = .zero
    private var runningSince: ContinuousClock.Instant?
    public internal(set) var progress = TransferProgress()
    /// Smoothed over the last seconds; nil until there is a measurement.
    public internal(set) var bytesPerSecond: Double?
    public internal(set) var startedAt: Date?
    public internal(set) var finishedAt: Date?
    /// Files of a directory that failed, the first ones only.
    public internal(set) var failedEntries: [TransferEntryFailure] = []
    public internal(set) var failedCount = 0
    /// Bytes that did not move again because an interrupted file continued.
    public internal(set) var resumedBytes: UInt64 = 0
    /// Times the item connected again after its connection was lost.
    public internal(set) var reconnectCount = 0

    @ObservationIgnored let memory = TransferMemory()
    /// Order in which items settled, for trimming the history oldest first.
    @ObservationIgnored var settledSequence: UInt64 = 0

    init(
        id: UUID = UUID(), batchID: UUID, target: ConnectTarget, direction: TransferDirection, localURL: URL,
        remotePath: SFTPPath, destinationName: String, isDirectory: Bool, policy: TransferConflictPolicy,
        size: UInt64?, createdAt: Date, requester: TransferRequester? = nil, hasLocalFile: Bool = true
    ) {
        self.id = id
        self.batchID = batchID
        self.target = target
        self.direction = direction
        self.localURL = localURL
        self.remotePath = remotePath
        self.destinationName = destinationName
        self.isDirectory = isDirectory
        self.policy = policy
        self.createdAt = createdAt
        self.requester = requester
        self.hasLocalFile = hasLocalFile
        if !isDirectory, let size {
            progress.totalBytes = size
            progress.totalFiles = 1
        }
    }

    /// Bytes per second over the time the item was running. Bytes that a resume did not move
    /// again are left out. Nil before anything moved.
    public var averageBytesPerSecond: Double? {
        let elapsed = runningTime + (runningSince.map { ContinuousClock.now - $0 } ?? .zero)
        let moved = progress.completedBytes - min(resumedBytes, progress.completedBytes)
        guard elapsed > .zero, moved > 0 else { return nil }
        return Double(moved) / elapsed.seconds
    }

    private func measure(from previous: TransferState) {
        if previous.isSettled, state == .queued { runningTime = .zero }
        if state == .running {
            runningSince = runningSince ?? .now
        } else if let since = runningSince {
            runningTime += ContinuousClock.now - since
            runningSince = nil
        }
    }

    public var hostID: UUID? {
        if case .host(let id) = target { return id }
        return nil
    }

    /// The name of the source.
    public var name: String {
        if !hasLocalFile { return destinationName }
        return switch direction {
        case .upload: localURL.lastPathComponent
        case .download: remotePath.lastComponent.string
        }
    }

    /// Where the result is, or where it will be: the remote path of an upload, the local
    /// path of a download.
    public var destinationDescription: String {
        switch direction {
        case .upload: remotePath.appending(destinationName).string
        case .download: localURL.appendingPathComponent(destinationName).path
        }
    }

    /// The file or folder on this Mac, nil when the content is not a file here.
    public var localPath: String? {
        guard hasLocalFile else { return nil }
        return switch direction {
        case .upload: localURL.path
        case .download: localURL.appendingPathComponent(destinationName).path
        }
    }

    /// The file or folder on the server.
    public var serverPath: String {
        switch direction {
        case .upload: remotePath.appending(destinationName).string
        case .download: remotePath.string
        }
    }

    /// The local file to reveal in Finder: the source of an upload, the result of a download.
    public var revealURL: URL {
        switch direction {
        case .upload: localURL
        case .download: localURL.appendingPathComponent(destinationName, isDirectory: isDirectory)
        }
    }

    /// Seconds left at the current speed, nil while unknown.
    public var remainingSeconds: TimeInterval? {
        guard let total = progress.totalBytes, let speed = bytesPerSecond, speed > 1 else { return nil }
        let left = total > progress.completedBytes ? total - progress.completedBytes : 0
        return Double(left) / speed
    }
}

/// What an item keeps between runs: after a pause, a reconnect or a retry the files it
/// finished are not asked about or sent again.
final class TransferMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = Set<String>()
    private var partials = Set<PartialReference>()

    func isCompleted(_ path: String) -> Bool { lock.withLock { completed.contains(path) } }
    func complete(_ path: String) { lock.withLock { _ = completed.insert(path) } }
    var completedCount: Int { lock.withLock { completed.count } }
    /// Drops the finished paths of an item that cannot run again.
    func forgetCompleted() { lock.withLock { completed.removeAll() } }

    private var preparedRoot: String?
    private var pinnedRoute: RouteKey?

    /// Pins `route` when none is pinned. Returns false when another route is pinned.
    func pin(_ route: RouteKey) -> Bool {
        lock.withLock {
            if let pinnedRoute { return pinnedRoute == route }
            pinnedRoute = route
            return true
        }
    }

    /// The directory a directory item writes into, once a run made or chose it. Later
    /// runs use it without asking again.
    var root: String? {
        get { lock.withLock { preparedRoot } }
        set { lock.withLock { preparedRoot = newValue } }
    }

    private var preparedRootIdentity: SFTPLocalDirectoryIdentity?

    /// The directory `root` named when a run made or chose it.
    var rootIdentity: SFTPLocalDirectoryIdentity? {
        get { lock.withLock { preparedRootIdentity } }
        set { lock.withLock { preparedRootIdentity = newValue } }
    }

    /// True when an earlier run was moving this file when it stopped. If the target
    /// exists now at full size, that run published it before the connection ended.
    func wasInProgress(_ partial: PartialReference) -> Bool { lock.withLock { partials.contains(partial) } }

    func begin(_ partial: PartialReference) { lock.withLock { _ = partials.insert(partial) } }
    func end(_ partial: PartialReference) { lock.withLock { _ = partials.remove(partial) } }
    var openPartials: [PartialReference] { lock.withLock { Array(partials) } }
    func forgetPartials() { lock.withLock { partials.removeAll() } }
}

/// A file that may have a resumable partial next to it: the target of a transfer that
/// was interrupted.
struct PartialReference: Hashable, Sendable {
    enum Side: Hashable, Sendable {
        case local(directory: String)
        case remote(directory: SFTPPath)
    }

    var side: Side
    var name: Data
    /// The source path recorded in the partial's record: the remote path of a download,
    /// the remote target of an upload.
    var recordedPath: Data

    var target: SFTPPartialTarget { SFTPPartialTarget(name: name, remotePath: SFTPPath(bytes: recordedPath)) }
}

/// Counters a running item updates from any task. The engine copies them to the item a
/// few times a second.
final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var state = TransferProgress()
    private var countingDone = false
    private var failures: [TransferEntryFailure] = []
    private var failureCount = 0
    private var skipped = 0
    private var transferredFiles = 0
    private var transferredBytes: UInt64 = 0
    private var resumed: UInt64 = 0
    static let retainedFailures = 50

    init(total: UInt64?, files: Int?) {
        state.totalBytes = total
        state.totalFiles = files
        countingDone = total != nil
    }

    func setTotals(bytes: UInt64, files: Int) {
        lock.withLock {
            state.totalBytes = bytes
            state.totalFiles = files
            countingDone = true
        }
    }

    /// Starts a new run. Files and bytes moved by earlier runs stay counted in the
    /// outcome; the earlier run's progress is booked again as the run passes it.
    func reset() {
        lock.withLock {
            state.completedBytes = 0
            state.completedFiles = 0
            state.currentFile = nil
            failures = []
            failureCount = 0
        }
    }

    /// A file an earlier run of the item finished or skipped.
    func alreadyDone(bytes: UInt64) {
        lock.withLock {
            state.completedBytes &+= bytes
            state.completedFiles += 1
        }
    }

    private var movedBytes: UInt64 = 0

    func advance(_ bytes: UInt64) {
        lock.withLock {
            state.completedBytes &+= bytes
            movedBytes &+= bytes
        }
    }

    /// Bytes ever advanced, never taken back: grows while data moves.
    var moved: UInt64 { lock.withLock { movedBytes } }

    /// Books a finished item as complete, including entries that were left out.
    func completeTotals() {
        lock.withLock {
            if let total = state.totalBytes { state.completedBytes = max(state.completedBytes, total) }
            if let files = state.totalFiles { state.completedFiles = max(state.completedFiles, files) }
            state.currentFile = nil
        }
    }
    func rollback(_ bytes: UInt64) {
        lock.withLock { state.completedBytes = state.completedBytes > bytes ? state.completedBytes - bytes : 0 }
    }

    func begin(_ path: String) { lock.withLock { state.currentFile = path } }

    func finished(bytes: UInt64, moved: UInt64) {
        lock.withLock {
            state.completedFiles += 1
            transferredFiles += 1
            transferredBytes &+= moved
            if bytes > moved { resumed &+= bytes - moved }
        }
    }

    func skip(bytes: UInt64) {
        lock.withLock {
            state.completedBytes &+= bytes
            state.completedFiles += 1
            skipped += 1
        }
    }

    func fail(_ path: String, _ error: SFTPError, bytes: UInt64) {
        lock.withLock {
            state.completedBytes &+= bytes
            state.completedFiles += 1
            failureCount += 1
            if failures.count < Self.retainedFailures {
                failures.append(TransferEntryFailure(path: path, error: error))
            }
        }
    }

    var snapshot: TransferProgress {
        lock.withLock {
            var value = state
            if let total = value.totalBytes { value.totalBytes = max(total, value.completedBytes) }
            if !countingDone { value.totalBytes = nil }
            return value
        }
    }

    var failureSnapshot: (entries: [TransferEntryFailure], count: Int) { lock.withLock { (failures, failureCount) } }
    var resumedBytes: UInt64 { lock.withLock { resumed } }
    var outcome: TransferOutcome {
        lock.withLock {
            TransferOutcome(transferredFiles: transferredFiles, transferredBytes: transferredBytes, skippedFiles: skipped)
        }
    }
}
