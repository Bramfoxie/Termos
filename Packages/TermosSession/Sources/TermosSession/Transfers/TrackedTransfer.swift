import Foundation
import Observation
import TermosSFTP

/// Who asked for a transfer that the engine only lists.
public struct TransferRequester: Sendable, Equatable {
    /// The name of the agent session, as its tab shows it.
    public var sessionName: String
    public var sessionStarted: Date

    public init(sessionName: String, sessionStarted: Date) {
        self.sessionName = sessionName
        self.sessionStarted = sessionStarted
    }
}

/// One file that another part of the app moves over a connection of its own.
public struct TrackedTransferRequest: Sendable, Equatable {
    public var id: UUID
    public var target: ConnectTarget
    public var direction: TransferDirection
    /// Nil when the content travels in the request itself and no local file is involved.
    public var localPath: String?
    public var remotePath: String
    public var size: UInt64?
    public var requester: TransferRequester

    public init(
        id: UUID = UUID(), target: ConnectTarget, direction: TransferDirection, localPath: String?, remotePath: String,
        size: UInt64?, requester: TransferRequester
    ) {
        self.id = id
        self.target = target
        self.direction = direction
        self.localPath = localPath
        self.remotePath = remotePath
        self.size = size
        self.requester = requester
    }
}

/// The byte counters of a tracked transfer, updated from any task.
public final class TransferCounter: Sendable {
    let meter: TransferMeter

    init(size: UInt64?) {
        meter = TransferMeter(total: size, files: 1)
    }

    public func setTotal(_ bytes: UInt64) {
        meter.setTotals(bytes: bytes, files: 1)
    }

    /// Ahead of the item's progress, which is published a few times a second.
    public var completedBytes: UInt64 { meter.snapshot.completedBytes }

    public func advance(_ bytes: Int) {
        meter.advance(UInt64(max(0, bytes)))
    }
}

/// A transfer the caller runs and the engine shows. The caller ends it with `finish`.
@MainActor
public final class TrackedTransfer {
    public let item: TransferItem
    public let counter: TransferCounter
    /// True once the user cancelled it in the app. The caller then stops moving data.
    public private(set) var isCancelledByUser = false

    private weak var engine: TransferEngine?
    private let cancel: @MainActor () -> Void
    private var ticker: Task<Void, Never>?
    private var gauge = SpeedGauge()

    init(item: TransferItem, engine: TransferEngine, cancel: @escaping @MainActor () -> Void) {
        self.item = item
        self.engine = engine
        self.cancel = cancel
        counter = TransferCounter(size: item.progress.totalBytes)
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tick()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// Data started to move.
    public func started() {
        guard item.state == .connecting(nil) else { return }
        item.state = .running
    }

    /// Ends the transfer. Later calls do nothing.
    public func finish(_ state: TransferState) {
        guard ticker != nil else { return }
        ticker?.cancel()
        ticker = nil
        if case .finished = state { counter.meter.completeTotals() }
        item.progress = counter.meter.snapshot
        engine?.trackedEnded(self, state: state)
    }

    func userCancelled() {
        guard !isCancelledByUser else { return }
        isCancelledByUser = true
        cancel()
    }

    private func tick() {
        item.progress = counter.meter.snapshot
        gauge.sample(item)
    }
}

/// The smoothed speed of a running item, from the bytes between two ticks.
@MainActor
struct SpeedGauge {
    private var last: (time: ContinuousClock.Instant, bytes: UInt64)?

    mutating func sample(_ item: TransferItem) {
        let now = ContinuousClock.now
        let bytes = item.progress.completedBytes
        guard case .running = item.state else {
            if case .conflict = item.state {
                last = (now, bytes)
            } else {
                item.bytesPerSecond = nil
                last = nil
            }
            return
        }
        if let last {
            let seconds = (now - last.time).seconds
            if seconds > 0.05, bytes >= last.bytes {
                let rate = Double(bytes - last.bytes) / seconds
                item.bytesPerSecond = item.bytesPerSecond.map { $0 * 0.75 + rate * 0.25 } ?? rate
            }
        }
        last = (now, bytes)
    }
}

extension TransferEngine {
    /// Lists a transfer the caller runs. `cancel` runs when the user cancels it. It takes no
    /// place in the queue and has no pause or retry.
    public func track(_ request: TrackedTransferRequest, cancel: @escaping @MainActor () -> Void) -> TrackedTransfer {
        let remote = SFTPPath(request.remotePath)
        let local = URL(fileURLWithPath: request.localPath ?? "/")
        let isUpload = request.direction == .upload
        let item = TransferItem(
            id: request.id, batchID: request.id, target: request.target, direction: request.direction,
            localURL: isUpload ? local : local.deletingLastPathComponent(),
            remotePath: isUpload ? remote.parent : remote,
            destinationName: isUpload || request.localPath == nil ? remote.lastComponent.string : local.lastPathComponent,
            isDirectory: false, policy: .overwrite, size: request.size, createdAt: context.clock.now,
            requester: request.requester, hasLocalFile: request.localPath != nil)
        item.startedAt = item.createdAt
        item.state = .connecting(nil)
        let tracked = TrackedTransfer(item: item, engine: self, cancel: cancel)
        add(tracked)
        return tracked
    }
}
