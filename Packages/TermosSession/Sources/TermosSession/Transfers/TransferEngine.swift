import Foundation
import Observation
import TermosSFTP
import TermosSSH

/// Runs uploads and downloads on the shared connections of the session engine.
///
/// Each running item opens its own sftp subsystem on the pooled connection of its host,
/// so a transfer needs no open tab and asks the same prompts as a session. Items run in
/// queue order, at most `maximumConcurrentTransfers` at a time.
@MainActor
@Observable
public final class TransferEngine {
    /// Every item in the order it was queued, until it is removed.
    public private(set) var items: [TransferItem] = []
    public var maximumConcurrentTransfers = 3 {
        didSet { schedule() }
    }
    /// Files of one directory that move at the same time.
    @ObservationIgnored public var filesInParallel = 4
    /// Called when an item finished, failed or was cancelled.
    @ObservationIgnored public var onItemSettled: ((TransferItem) -> Void)?
    /// Settled items kept in `items`. Past it the oldest finished or cancelled items leave
    /// first, then the oldest failed ones. Paused and active items always stay.
    @ObservationIgnored var historyLimit = 200
    @ObservationIgnored private var settledCount: UInt64 = 0

    @ObservationIgnored let context: SessionContext
    @ObservationIgnored private var runners: [UUID: TransferRunner] = [:]
    @ObservationIgnored private var tracked: [UUID: TrackedTransfer] = [:]
    /// Held while data moves. Without it App Nap throttles a hidden app and its transfers.
    /// An app that already naps when the transfer starts, as one an agent calls often does,
    /// stays at utility priority unless the activity is also latency critical.
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    var keepsAppNapAway: Bool { activity != nil }
    @ObservationIgnored private var batchPolicies: [UUID: TransferConflictPolicy] = [:]
    @ObservationIgnored private var conflicts: [UUID: PendingConflict] = [:]
    @ObservationIgnored private var conflictTurns: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var shuttingDown = false
    /// Removals of partial files that are under way, so that shutdown can wait for them.
    @ObservationIgnored private var cleanups: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cleanupsClosed = false
    var pendingCleanups: Int { cleanups.count }

    private struct PendingConflict {
        let conflict: TransferConflict
        let continuation: CheckedContinuation<TransferConflictResolution, any Error>
    }

    init(context: SessionContext) {
        self.context = context
    }

    public func item(_ id: UUID) -> TransferItem? {
        items.first { $0.id == id }
    }

    /// Items that run or wait to run.
    public var activeCount: Int { items.filter { $0.state.isActive }.count }

    /// Queues one upload per local file or directory into a remote directory.
    @discardableResult
    public func upload(
        _ urls: [URL], to directory: SFTPPath, on target: ConnectTarget, policy: TransferConflictPolicy = .ask
    ) -> [TransferItem] {
        let batch = UUID()
        let queued = urls.map { url in
            let info = LocalInfo.of(url.path, follow: true)
            return TransferItem(
                batchID: batch, target: target, direction: .upload, localURL: url, remotePath: directory,
                destinationName: url.lastPathComponent, isDirectory: info?.kind == .directory, policy: policy,
                size: info?.size, createdAt: context.clock.now)
        }
        enqueue(queued)
        return queued
    }

    /// Queues one download per remote item into a local directory.
    @discardableResult
    public func download(
        _ sources: [RemoteSource], from target: ConnectTarget, to directory: URL, policy: TransferConflictPolicy = .ask
    ) -> [TransferItem] {
        let batch = UUID()
        let queued = sources.map { source in
            TransferItem(
                batchID: batch, target: target, direction: .download, localURL: directory, remotePath: source.path,
                destinationName: source.path.lastComponent.string, isDirectory: source.isDirectory, policy: policy,
                size: source.size, createdAt: context.clock.now)
        }
        enqueue(queued)
        return queued
    }

    /// Queues a download to a local path the user named, such as from a save panel.
    @discardableResult
    public func download(
        _ source: RemoteSource, from target: ConnectTarget, toFile url: URL, policy: TransferConflictPolicy = .ask
    ) -> TransferItem {
        let item = TransferItem(
            batchID: UUID(), target: target, direction: .download, localURL: url.deletingLastPathComponent(),
            remotePath: source.path, destinationName: url.lastPathComponent, isDirectory: source.isDirectory,
            policy: policy, size: source.size, createdAt: context.clock.now)
        enqueue([item])
        return item
    }

    private func enqueue(_ new: [TransferItem]) {
        guard !shuttingDown else { return }
        items.append(contentsOf: new)
        for item in new {
            watchState(of: item)
            pinRoute(item)
        }
        schedule()
    }

    private func watchState(of item: TransferItem) {
        item.stateChanged = { [weak self] in self?.updateActivity() }
        updateActivity()
    }

    private func updateActivity() {
        let moving = items.contains { $0.state.movesData }
        if moving, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Transferring files")
        } else if !moving, let held = activity {
            ProcessInfo.processInfo.endActivity(held)
            activity = nil
        }
    }

    /// Records the route the item was queued for, so an edit of the host before or between
    /// runs cannot send the rest of it to another server.
    private func pinRoute(_ item: TransferItem) {
        let resolver = context.resolver
        let target = item.target
        let memory = item.memory
        Task {
            guard let route = try? await resolver.route(for: target) else { return }
            _ = memory.pin(route.key)
        }
    }

    func add(_ transfer: TrackedTransfer) {
        guard !shuttingDown else {
            transfer.userCancelled()
            transfer.item.state = .cancelled
            return
        }
        tracked[transfer.item.id] = transfer
        items.append(transfer.item)
        watchState(of: transfer.item)
    }

    func trackedEnded(_ transfer: TrackedTransfer, state: TransferState) {
        guard tracked.removeValue(forKey: transfer.item.id) != nil else { return }
        settle(transfer.item, state)
    }

    /// Stops a running or queued item and keeps its partial files for resume.
    public func pause(_ id: UUID) {
        guard let item = item(id), item.requester == nil, item.state.isActive else { return }
        if let runner = runners[id] {
            Task { await stop(runner, as: .paused) }
        } else {
            item.state = .paused
        }
    }

    public func resume(_ id: UUID) {
        guard let item = item(id), item.state == .paused else { return }
        item.state = .queued
        schedule()
    }

    /// Stops an item for good and removes the partial files it left.
    public func cancel(_ id: UUID) {
        guard let item = item(id), !item.state.isSettled else { return }
        if let transfer = tracked[id] {
            transfer.userCancelled()
            return
        }
        if let runner = runners[id] {
            // Recorded now, so a shutdown that comes before the stop still removes the partials.
            runner.cleansUpOnStop = true
            Task { await stop(runner, as: .cancelled) }
        } else {
            let partials = item.memory.openPartials
            item.memory.forgetPartials()
            settle(item, .cancelled)
            if !partials.isEmpty { cleanUpLater(partials, item: item) }
        }
    }

    /// Queues a failed or cancelled item again. Files it finished before are not sent again.
    public func retry(_ id: UUID) {
        guard let item = item(id), item.requester == nil, item.state.isSettled, !isFinished(item) else { return }
        item.state = .queued
        item.finishedAt = nil
        item.failedEntries = []
        item.failedCount = 0
        schedule()
    }

    /// Removes an item that is not running from the list, with the partial files a
    /// paused or failed item left.
    public func remove(_ id: UUID) {
        guard let item = item(id), runners[id] == nil, tracked[id] == nil else { return }
        if item.state == .queued || item.state == .paused { item.state = .cancelled }
        let partials = item.memory.openPartials
        item.memory.forgetPartials()
        if !partials.isEmpty { cleanUpLater(partials, item: item) }
        items.removeAll { $0.id == id }
    }

    /// Removes finished and cancelled items, with any partial files an earlier cleanup could
    /// not remove. Failed items stay so they can be retried.
    public func clearFinished() {
        let cleared = items.filter { item in
            switch item.state {
            case .finished, .cancelled: true
            default: false
            }
        }
        for item in cleared {
            let partials = item.memory.openPartials
            item.memory.forgetPartials()
            if !partials.isEmpty { cleanUpLater(partials, item: item) }
        }
        let ids = Set(cleared.map(\.id))
        items.removeAll { ids.contains($0.id) }
    }

    /// Skips the wait before the next reconnect of every item.
    public func retryNow() {
        for runner in runners.values { runner.retrySignal.fire() }
    }

    /// Answers the host key or secret prompt an item's connection waits for.
    public func answer(_ answer: PromptAnswer, for id: UUID) {
        guard case .waitingForUser(let prompt) = item(id)?.state else { return }
        self.answer(answer, to: prompt, for: id)
    }

    /// Answers `shown` if the item still waits for it.
    public func answer(_ answer: PromptAnswer, to shown: SessionPrompt, for id: UUID) {
        guard item(id)?.state == .waitingForUser(shown) else { return }
        runners[id]?.answer(answer, to: shown)
    }

    /// Answers a conflict. With `applyToAll` every later conflict of the same batch gets
    /// the same answer, and so do the batch's other items that wait now.
    public func resolve(_ conflictID: UUID, with resolution: TransferConflictResolution, applyToAll: Bool = false) {
        guard let (itemID, pending) = conflicts.first(where: { $0.value.conflict.id == conflictID }),
            let item = item(itemID)
        else { return }
        if applyToAll {
            batchPolicies[item.batchID] = resolution.policy
            for (otherID, other) in conflicts where otherID != itemID {
                guard let otherItem = self.item(otherID), otherItem.batchID == item.batchID else { continue }
                finishConflict(otherID, other, with: .success(resolution))
            }
        }
        finishConflict(itemID, pending, with: .success(resolution))
    }

    private func finishConflict(
        _ itemID: UUID, _ pending: PendingConflict, with result: Result<TransferConflictResolution, any Error>
    ) {
        conflicts[itemID] = nil
        if let item = item(itemID), case .conflict = item.state { item.state = .running }
        pending.continuation.resume(with: result)
        if var turns = conflictTurns[itemID], !turns.isEmpty {
            let next = turns.removeFirst()
            conflictTurns[itemID] = turns
            next.resume()
        }
    }

    /// Decides what to do with an existing target: the batch answer, the item's policy,
    /// or the user's answer. Conflicts of one item are asked one at a time.
    func resolveConflict(_ query: ConflictQuery, for item: TransferItem) async throws -> TransferConflictResolution {
        while true {
            try Task.checkCancellation()
            if let fixed = (batchPolicies[item.batchID] ?? item.policy).resolution { return fixed }
            if conflicts[item.id] == nil { break }
            await withCheckedContinuation { continuation in conflictTurns[item.id, default: []].append(continuation) }
        }
        let others = items.filter { $0.batchID == item.batchID && $0.id != item.id && $0.state.isActive }.count
        let conflict = TransferConflict(
            id: UUID(), itemID: item.id, direction: item.direction, name: query.name, location: query.location,
            existing: query.existing, incoming: query.incoming, canReplace: query.canReplace, othersInBatch: others)
        let itemID = item.id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                conflicts[itemID] = PendingConflict(conflict: conflict, continuation: continuation)
                item.state = .conflict(conflict)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abortConflicts(itemID) }
        }
    }

    /// Ends the conflict an item shows and wakes the files that wait to ask, so a
    /// stopped item can unwind.
    func abortConflicts(_ itemID: UUID) {
        if let pending = conflicts[itemID] {
            conflicts[itemID] = nil
            pending.continuation.resume(throwing: CancellationError())
        }
        let turns = conflictTurns.removeValue(forKey: itemID) ?? []
        for turn in turns { turn.resume() }
    }

    private func isFinished(_ item: TransferItem) -> Bool {
        if case .finished = item.state { return true }
        return false
    }

    func schedule() {
        guard !shuttingDown else { return }
        var running = runners.count
        for item in items where item.state == .queued && runners[item.id] == nil {
            guard running < max(1, maximumConcurrentTransfers) else { break }
            let runner = TransferRunner(item: item, engine: self)
            runners[item.id] = runner
            running += 1
            runner.start()
        }
    }

    /// Called by a runner whose item settled by itself: finished, or failed.
    func runnerEnded(_ runner: TransferRunner, state: TransferState) {
        guard runners[runner.item.id] === runner else { return }
        runners[runner.item.id] = nil
        settle(runner.item, state)
        schedule()
    }

    func settle(_ item: TransferItem, _ state: TransferState) {
        item.state = state
        if state.isSettled {
            item.finishedAt = context.clock.now
            item.bytesPerSecond = nil
            settledCount += 1
            item.settledSequence = settledCount
            onItemSettled?(item)
            trimHistory()
        }
    }

    private func trimHistory() {
        let settled = items.filter { $0.state.isSettled && runners[$0.id] == nil }
        let excess = settled.count - historyLimit
        guard excess > 0 else { return }
        let dropped = settled
            .sorted { (Self.isFailed($0) ? 1 : 0, $0.settledSequence) < (Self.isFailed($1) ? 1 : 0, $1.settledSequence) }
            .prefix(excess)
        for item in dropped {
            let partials = item.memory.openPartials
            item.memory.forgetPartials()
            if !partials.isEmpty { cleanUpLater(partials, item: item) }
        }
        let ids = Set(dropped.map(\.id))
        items.removeAll { ids.contains($0.id) }
    }

    private static func isFailed(_ item: TransferItem) -> Bool {
        if case .failed = item.state { return true }
        return false
    }

    private func stop(_ runner: TransferRunner, as state: TransferState) async {
        guard runners[runner.item.id] === runner else { return }
        await runner.stop(cleaningUp: state == .cancelled)
        guard runners[runner.item.id] === runner else { return }
        runners[runner.item.id] = nil
        let settled = runner.completedState ?? state
        settle(runner.item, settled)
        // A run stopped while it waited to reconnect had no client to clean up with, and
        // a cleanup that ran out of time leaves the rest in the item's memory.
        if settled == .cancelled {
            let partials = runner.item.memory.openPartials
            runner.item.memory.forgetPartials()
            if !partials.isEmpty { cleanUpLater(partials, item: runner.item) }
        }
        schedule()
    }

    /// Removes partials of an item that is not running. Without an open connection to the
    /// host it opens one, but gives up instead of asking the user anything. What could not
    /// be removed stays in the item's memory, so removing or clearing the item tries again.
    func cleanUpLater(_ partials: [PartialReference], item: TransferItem) {
        guard !cleanupsClosed else { return }
        let memory = item.memory
        let target = item.target
        let id = UUID()
        cleanups[id] = Task { [weak self, context] in
            let left = await Self.cleanUp(partials, target: target, context: context)
            for partial in left { memory.begin(partial) }
            self?.cleanups[id] = nil
        }
    }

    static let cleanupLimit: Duration = .seconds(60)

    private static func cleanUp(
        _ partials: [PartialReference], target: ConnectTarget, context: SessionContext
    ) async -> [PartialReference] {
        guard let route = try? await context.resolver.route(for: target) else { return partials }
        let identity = route.target.address
        var left = partials.filter { reference in
            guard case .local = reference.side else { return false }
            return !PartialCleanup.removeLocal(reference, identity: identity)
        }
        let remote = partials.filter { if case .remote = $0.side { true } else { false } }
        guard !remote.isEmpty else { return left }
        let user = UUID()
        let abort = CleanupAbort()
        let work = Task { @MainActor () -> [PartialReference] in
            let connection: any SSHConnection
            do {
                connection = try await context.pool.acquire(route, user: user) { event in
                    if case .progress(_, _?) = event { abort.task?.cancel() }
                }
            } catch {
                return remote
            }
            defer { context.pool.release(user: user, key: route.key) }
            guard !Task.isCancelled, let client = try? await connection.openSFTP() else { return remote }
            // Closing ends the requests that do not watch for cancellation.
            let left = await withTaskCancellationHandler {
                await PartialCleanup.removeRemote(remote, identity: identity, client: client)
            } onCancel: {
                Task { await client.close() }
            }
            await client.close()
            return left
        }
        abort.task = work
        let timer = Task {
            try? await Task.sleep(for: cleanupLimit)
            work.cancel()
        }
        let removedLeft = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        timer.cancel()
        left += removedLeft
        return left
    }

    /// Stops every item and waits at most `deadline` for them and for the removal of partial
    /// files already asked for; removals still running then are cancelled. Items that are not
    /// finished are marked cancelled. Unless the user cancelled them, their partial files stay,
    /// so uploading or downloading the same file again continues them.
    public func shutdown(deadline: Duration) async {
        shuttingDown = true
        let running = Array(runners.values)
        runners.removeAll()
        for runner in running {
            runner.beginStopping()
            runner.item.state = .cancelled
        }
        for transfer in tracked.values { transfer.userCancelled() }
        tracked.removeAll()
        for item in items where item.state.isActive || item.state == .paused { item.state = .cancelled }
        let work = Task {
            await withTaskGroup(of: Void.self) { group in
                for runner in running { group.addTask { await self.finishStopping(runner) } }
            }
            while let cleanup = cleanups.values.first { await cleanup.value }
        }
        await Self.wait(for: work, atMost: deadline)
        cleanupsClosed = true
        let unfinished = Array(cleanups.values)
        guard !unfinished.isEmpty else { return }
        for cleanup in unfinished { cleanup.cancel() }
        await Self.wait(for: Task { for cleanup in unfinished { await cleanup.value } }, atMost: .seconds(1))
    }

    private func finishStopping(_ runner: TransferRunner) async {
        await runner.stop(cleaningUp: false)
        // `stop(_:as:)` leaves a runner that shutdown took over, so what it would remove later is removed here.
        guard runner.cleansUpOnStop else { return }
        let partials = runner.item.memory.openPartials
        runner.item.memory.forgetPartials()
        if !partials.isEmpty { cleanUpLater(partials, item: runner.item) }
    }

    private static func wait(for task: Task<Void, Never>, atMost limit: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let race = FirstOf(continuation)
            let timer = Task {
                try? await Task.sleep(for: limit)
                race.finish()
            }
            Task {
                await task.value
                timer.cancel()
                race.finish()
            }
        }
    }
}

/// One run of an item at a time: connection, reconnects, progress and speed.
@MainActor
final class TransferRunner {
    let item: TransferItem
    private weak var engine: TransferEngine?
    private let context: SessionContext
    /// The pool user of this runner. A new run of the item gets a new runner.
    private let user = UUID()
    private let meter: TransferMeter
    private var key: RouteKey?
    private var client: SFTPClient?
    private var task: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var backoff: BackoffCounter
    private var stopping = false
    var cleansUpOnStop = false
    let retrySignal = RetrySignal()

    init(item: TransferItem, engine: TransferEngine) {
        self.item = item
        self.engine = engine
        context = engine.context
        meter = TransferMeter(total: item.isDirectory ? nil : item.progress.totalBytes, files: item.isDirectory ? nil : 1)
        backoff = BackoffCounter(policy: engine.context.transferPolicy)
    }

    func start() {
        item.startedAt = item.startedAt ?? context.clock.now
        item.state = .connecting(nil)
        task = Task { [weak self] in await self?.run() }
        ticker = Task { [weak self] in
            var gauge = SpeedGauge()
            while !Task.isCancelled {
                guard let self else { return }
                self.publish()
                gauge.sample(self.item)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func answer(_ answer: PromptAnswer, to prompt: SessionPrompt) {
        guard let key else { return }
        context.pool.answer(answer, to: prompt, key: key)
    }

    /// Ends the run and waits for it. With `cleaningUp`, partial files are removed.
    /// Stops state changes at once; the shell of the run ends in `stop(cleaningUp:)`.
    func beginStopping() {
        stopping = true
        task?.cancel()
    }

    func stop(cleaningUp: Bool) async {
        stopping = true
        cleansUpOnStop = cleansUpOnStop || cleaningUp
        engine?.abortConflicts(item.id)
        task?.cancel()
        await task?.value
        ticker?.cancel()
        // The progress shown stays where the run stopped instead of dropping by the
        // files that were cut off.
        item.bytesPerSecond = nil
    }

    private func publish() {
        item.progress = meter.snapshot
        let failures = meter.failureSnapshot
        item.failedEntries = failures.entries
        item.failedCount = failures.count
        item.resumedBytes = meter.resumedBytes
    }

    private func run() async {
        guard let loss = await runOnce() else { return }
        await reconnect(
            after: loss, policy: context.transferPolicy, clock: context.clock, signal: retrySignal,
            nextAttempt: { backoff.next() },
            isStopped: { stopping || Task.isCancelled },
            waiting: { attempt, nextRetry in
                item.state = .reconnecting(attempt: attempt, nextRetry: nextRetry)
                if nextRetry == nil { item.reconnectCount += 1 }
            },
            gaveUp: { end(.failed(.reconnectGaveUp($0.sftpError ?? .connectionLost))) },
            attempt: { await runOnce() })
    }

    /// The failure to reconnect after, nil when the run ended or was stopped.
    private func runOnce() async -> TransferFailure? {
        meter.reset()
        let before = meter.moved
        var reported: (any Error)?
        do {
            try await attempt()
        } catch {
            reported = error
        }
        if stopping {
            await endAttempt(cleaningUp: cleansUpOnStop)
            return nil
        }
        guard let error = reported else {
            await endAttempt(cleaningUp: false)
            finish()
            return nil
        }
        let failure = Self.failure(error)
        let reconnects = Self.reconnects(after: failure)
        await endAttempt(cleaningUp: !reconnects)
        guard reconnects else {
            end(.failed(failure))
            return nil
        }
        if meter.moved > before { backoff.reset() }
        return failure
    }

    private func attempt() async throws {
        let route: ConnectionRoute
        do {
            route = try await context.resolver.route(for: item.target)
        } catch {
            throw TransferFailure.connection(sessionFailure(error))
        }
        try Task.checkCancellation()
        guard item.memory.pin(route.key) else { throw TransferFailure.routeChanged }
        key = route.key
        if case .reconnecting = item.state {} else { item.state = .connecting(ConnectProgress(hops: route.hops)) }
        let connection: any SSHConnection
        do {
            connection = try await context.pool.acquire(route, user: user) { [weak self] event in
                self?.poolEvent(event)
            }
        } catch {
            throw TransferFailure.connection(sessionFailure(error))
        }
        try Task.checkCancellation()
        let client: SFTPClient
        do {
            client = try await connection.openSFTP(configuration: SFTPClientConfiguration(stallTimeout: .seconds(30)))
            self.client = client
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            // A connection that is still open refused the subsystem itself.
            if context.pool.connection(for: route.key) != nil { throw TransferFailure.sftpUnavailable }
            throw TransferFailure.sftp(.connectionLost)
        }
        try Task.checkCancellation()
        guard !stopping else { throw CancellationError() }
        item.state = item.isDirectory ? .preparing : .running
        let item = self.item
        let engine = self.engine
        let job = TransferJob(
            client: client, direction: item.direction, localURL: item.localURL, remotePath: item.remotePath,
            destinationName: item.destinationName, isDirectory: item.isDirectory, identity: route.target.address,
            meter: meter, memory: item.memory, filesInParallel: max(1, engine?.filesInParallel ?? 4),
            resolve: { query in
                guard let engine else { throw CancellationError() }
                return try await engine.resolveConflict(query, for: item)
            },
            renamed: { name in await MainActor.run { item.destinationName = name } },
            started: { await MainActor.run { if item.state == .preparing { item.state = .running } } })
        try await job.run()
    }

    private func poolEvent(_ event: PoolEvent) {
        switch event {
        case .progress(let progress, let prompt):
            switch item.state {
            case .connecting, .waitingForUser, .reconnecting:
                if let prompt {
                    item.state = .waitingForUser(prompt)
                } else if case .waitingForUser = item.state {
                    item.state = .connecting(progress)
                } else if case .connecting = item.state {
                    item.state = .connecting(progress)
                }
            default:
                break
            }
        case .lost:
            // The subsystem process dies with the connection, but closing the client
            // ends waiting requests at once instead of at the stall timeout.
            if let client { Task { await client.close() } }
        }
    }

    /// Closes the client of the attempt and gives up the connection. Partials are
    /// removed first when the item ends for good.
    private func endAttempt(cleaningUp: Bool) async {
        let client = self.client
        self.client = nil
        if cleaningUp {
            let partials = item.memory.openPartials
            item.memory.forgetPartials()
            if !partials.isEmpty {
                let identity = (try? await context.resolver.route(for: item.target))?.target.address ?? ""
                let left = await Self.removePartials(partials, identity: identity, client: client)
                for partial in left { item.memory.begin(partial) }
            }
        }
        if let client { await client.close() }
        if let key { context.pool.release(user: user, key: key) }
    }

    /// Runs outside the cancelled task, so the requests are not cancelled with it, and
    /// gives up after a few seconds on a server that does not answer.
    /// Returns the partials that may still be there.
    private static func removePartials(_ partials: [PartialReference], identity: String, client: SFTPClient?) async -> [PartialReference] {
        let work = Task.detached { () -> [PartialReference] in
            var left: [PartialReference] = []
            var remote: [PartialReference] = []
            for partial in partials {
                switch partial.side {
                case .local: if !PartialCleanup.removeLocal(partial, identity: identity) { left.append(partial) }
                case .remote: remote.append(partial)
                }
            }
            guard !remote.isEmpty else { return left }
            guard let client else { return left + remote }
            return left + (await PartialCleanup.removeRemote(remote, identity: identity, client: client))
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(3))
            work.cancel()
            await client?.close()
        }
        let left = await work.value
        timer.cancel()
        return left
    }

    private func finish() {
        let failures = meter.failureSnapshot
        if failures.count > 0, let first = failures.entries.first {
            end(.failed(.entries(failed: failures.count, first: first.error, path: first.path)))
        } else {
            meter.completeTotals()
            end(.finished(meter.outcome))
        }
    }

    /// The state the run reached by itself while a stop was requested.
    private(set) var completedState: TransferState?

    private func end(_ state: TransferState) {
        ticker?.cancel()
        publish()
        if case .finished = state {
            item.memory.forgetPartials()
            item.memory.forgetCompleted()
        }
        if stopping {
            completedState = state
            return
        }
        engine?.runnerEnded(self, state: state)
    }

    static func failure(_ error: any Error) -> TransferFailure {
        switch error {
        case let failure as TransferFailure: failure
        case let sftp as SFTPError: .sftp(sftp)
        case let session as SessionFailure: .connection(session)
        case let ssh as SSHError: .connection(.ssh(ssh))
        default: .sftp(.connectionLost)
        }
    }

    static func reconnects(after failure: TransferFailure) -> Bool {
        switch failure {
        case .sftp(let error):
            return error.endsConnection
        case .connection(let session):
            guard let ssh = session.sshError else { return false }
            return ReconnectPolicy.isRetryable(ssh)
        case .sftpUnavailable, .entries, .reconnectGaveUp, .routeChanged, .stopped:
            return false
        }
    }
}

/// Resumes a continuation once, from whichever caller comes first.
final class FirstOf: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func finish() {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}

/// Lets a cleanup's prompt handler cancel the cleanup, which releases its place in the pool.
@MainActor
private final class CleanupAbort {
    var task: Task<[PartialReference], Never>?
}
