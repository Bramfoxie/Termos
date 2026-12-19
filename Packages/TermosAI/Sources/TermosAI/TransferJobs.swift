import Foundation

/// How far a transfer has come.
public struct AITransferProgress: Sendable, Equatable {
    public var bytesDone: Int64
    /// Nil while the size is unknown.
    public var bytesTotal: Int64?
    public var bytesPerSecond: Int64?
    public var averageBytesPerSecond: Int64?
    public var secondsLeft: Int64?

    public init(
        bytesDone: Int64, bytesTotal: Int64? = nil, bytesPerSecond: Int64? = nil,
        averageBytesPerSecond: Int64? = nil, secondsLeft: Int64? = nil
    ) {
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.bytesPerSecond = bytesPerSecond
        self.averageBytesPerSecond = averageBytesPerSecond
        self.secondsLeft = secondsLeft
    }
}

/// Transfers of local files, which go on after the call that started them has returned.
actor AITransferJobs {
    struct Info: Sendable {
        let id: UUID
        let sessionID: UUID
        let hostID: UUID
        let direction: AIAbandonedTransfer.Direction
        let remotePath: String
    }

    private struct Job {
        let info: Info
        let task: Task<AIToolResult, Never>
        var result: AIToolResult?
    }

    static let maxRunning = 8
    static let maxRunningPerSession = 4
    static let keptResults = 64

    private var jobs: [UUID: Job] = [:]
    private var finished: [UUID] = []
    private var waiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var closed = false

    func info(_ id: UUID) -> Info? { jobs[id]?.info }

    func result(_ id: UUID) -> AIToolResult? { jobs[id]?.result }

    func hasRoom(session: UUID) -> Bool {
        let running = jobs.values.filter { $0.result == nil }
        return !closed && running.count < Self.maxRunning
            && running.count { $0.info.sessionID == session } < Self.maxRunningPerSession
    }

    /// Runs `work` apart from the calling request. False when there is no room for it, and
    /// `work` is not run then.
    func start(_ info: Info, _ work: @escaping @Sendable () async -> AIToolResult) -> Bool {
        guard hasRoom(session: info.sessionID) else { return false }
        let task = Task.detached { await work() }
        jobs[info.id] = Job(info: info, task: task)
        Task { self.finish(info.id, await task.value) }
        return true
    }

    /// Returns once the job ended, `limit` passed or the calling task was cancelled.
    func wait(for id: UUID, atMost limit: Duration, clock: any AIClock) async {
        guard jobs[id] != nil, jobs[id]?.result == nil, limit > .zero else { return }
        let waiter = UUID()
        let deadline = clock.monotonicTime() + limit
        let timer = Task {
            try? await clock.sleep(until: deadline)
            self.wake(id, waiter)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if jobs[id]?.result != nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id, default: [:]][waiter] = continuation
                }
            }
        } onCancel: {
            Task { await self.wake(id, waiter) }
        }
        timer.cancel()
    }

    /// Stops the job and returns how it ended, which can be success when it was about to end.
    func cancel(_ id: UUID) async -> AIToolResult? {
        guard let job = jobs[id] else { return nil }
        if let result = job.result { return result }
        job.task.cancel()
        let result = await job.task.value
        finish(id, result)
        return result
    }

    func shutdown() async {
        closed = true
        let running = jobs.values.filter { $0.result == nil }
        for job in running { job.task.cancel() }
        for job in running { finish(job.info.id, await job.task.value) }
    }

    private func wake(_ id: UUID, _ waiter: UUID) {
        waiters[id]?.removeValue(forKey: waiter)?.resume()
    }

    private func finish(_ id: UUID, _ result: AIToolResult) {
        guard jobs[id] != nil, jobs[id]?.result == nil else { return }
        jobs[id]?.result = result
        for continuation in (waiters.removeValue(forKey: id) ?? [:]).values { continuation.resume() }
        finished.append(id)
        while finished.count > Self.keptResults { jobs.removeValue(forKey: finished.removeFirst()) }
    }
}
