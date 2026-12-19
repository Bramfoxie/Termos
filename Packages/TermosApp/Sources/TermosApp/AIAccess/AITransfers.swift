import Foundation
import TermosAI
import TermosSession
import TermosSFTP
import TermosSSH

/// File transfers of agent sessions, under the registry's visibility, revision, route pinning and
/// redaction rules.
@MainActor
struct AITransfers {
    let registry: AISessionRegistry

    func upload(_ request: AIUploadRequest, source: any AIByteSource) async -> AITransferOutcome {
        guard let watch = registry.session(request.sessionID) else {
            await abandon(AIAbandonedTransfer(
                sessionID: request.sessionID, direction: .upload, remotePath: request.remotePath,
                localPath: request.localPath, failure: nil))
            return .notFound
        }
        return await watch.perform { await self.upload(request, source: source, watch: watch) }
    }

    private func upload(_ request: AIUploadRequest, source: any AIByteSource, watch: AIWatchSession) async -> AITransferOutcome {
        let mark = registry.recorder.start()
        if let refusal = await registry.check(watch, revision: request.revision) {
            await logUnstarted(
                request.sessionID, .upload, remotePath: request.remotePath, localPath: request.localPath,
                refusal: refusal, mark: mark)
            return refusal.transfer
        }
        guard let shown = await registry.shownPath(request.remotePath, watch: watch) else {
            await logUnstarted(
                request.sessionID, .upload, remotePath: request.remotePath, localPath: request.localPath,
                refusal: .notFound, mark: mark)
            return .notFound
        }
        let entry = watch.begin(.upload, text: shown, at: mark.date)
        let shownLocal = await shownLocalPath(request.localPath, watch: watch)
        let (outcome, tracked, cause) = await run(
            TrackedTransferRequest(
                id: request.id, target: .host(watch.hostID), direction: .upload, localPath: shownLocal,
                remotePath: shown, size: request.byteCount.map { UInt64(max($0, 0)) }, requester: requester(watch))
        ) { tracked in
            await self.performUpload(request, source: source, watch: watch, shown: shown, tracked: tracked)
        }
        var logged = await loggedPath(shown, local: request.localPath, watch: watch, localIsSource: true)
        var backupName: String?
        if case .recoveryRequired(let backup) = outcome {
            let name = await redactedName(of: backup, watch: watch)
            backupName = name
            logged += " (\(name))"
        }
        tracked.finish(state(after: outcome, cause: cause, backupName: backupName, tracked: tracked))
        finishTransfer(
            watch, entry: entry, action: .upload, path: logged, outcome: outcome, backupName: backupName, mark: mark)
        return outcome
    }

    func download(_ request: AIDownloadRequest, sink: any AIByteSink) async -> AITransferOutcome {
        guard let watch = registry.session(request.sessionID) else {
            await abandon(AIAbandonedTransfer(
                sessionID: request.sessionID, direction: .download, remotePath: request.remotePath,
                localPath: request.localPath, failure: nil))
            return .notFound
        }
        return await watch.perform { await self.download(request, sink: sink, watch: watch) }
    }

    private func download(_ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession) async -> AITransferOutcome {
        let mark = registry.recorder.start()
        if let refusal = await registry.check(watch, revision: request.revision) {
            await logUnstarted(
                request.sessionID, .download, remotePath: request.remotePath, localPath: request.localPath,
                refusal: refusal, mark: mark)
            return refusal.transfer
        }
        guard let shown = await registry.shownPath(request.remotePath, watch: watch) else {
            await logUnstarted(
                request.sessionID, .download, remotePath: request.remotePath, localPath: request.localPath,
                refusal: .notFound, mark: mark)
            return .notFound
        }
        let entry = watch.begin(.download, text: shown, at: mark.date)
        let shownLocal = await shownLocalPath(request.localPath, watch: watch)
        let (outcome, tracked, cause) = await run(
            TrackedTransferRequest(
                id: request.id, target: .host(watch.hostID), direction: .download, localPath: shownLocal,
                remotePath: shown, size: nil, requester: requester(watch))
        ) { tracked in
            await self.performDownload(request, sink: sink, watch: watch, shown: shown, tracked: tracked)
        }
        if case .completed = outcome, request.localPath != nil {
            // The file is saved by the caller, which reports with `saved`.
            registry.unsaved[request.id] = tracked
        } else {
            tracked.finish(state(after: outcome, cause: cause, backupName: nil, tracked: tracked))
        }
        let logged = await loggedPath(shown, local: request.localPath, watch: watch, localIsSource: false)
        finishTransfer(watch, entry: entry, action: .download, path: logged, outcome: outcome, mark: mark)
        return outcome
    }

    func progress(of id: UUID) -> AITransferProgress? {
        guard let item = registry.engine.transfers.item(id) else { return nil }
        let done = item.progress.completedBytes
        let total = item.progress.totalBytes
        let speed = item.state == .running ? item.bytesPerSecond : nil
        var left: Int64?
        if let total, let speed, speed >= 1, total >= done {
            left = Int64((Double(total - done) / speed).rounded(.up))
        }
        return AITransferProgress(
            bytesDone: Int64(clamping: done), bytesTotal: total.map { Int64(clamping: $0) },
            bytesPerSecond: speed.map { Int64($0) },
            averageBytesPerSecond: item.averageBytesPerSecond.map { Int64($0) }, secondsLeft: left)
    }

    func saved(_ id: UUID, failure: AIServiceFailure?) {
        guard let tracked = registry.unsaved.removeValue(forKey: id) else { return }
        guard let failure else {
            tracked.finish(.finished(TransferOutcome(
                transferredFiles: 1, transferredBytes: tracked.item.progress.completedBytes)))
            return
        }
        tracked.finish(state(after: .failed(failure), cause: nil, backupName: nil, tracked: tracked))
    }

    /// Lists the transfer while `work` moves its data. A cancel by the user in the app stops
    /// `work` and turns its outcome into `.cancelledByUser`.
    private func run(
        _ description: TrackedTransferRequest,
        _ work: @escaping @MainActor (TrackedTransfer) async -> (AITransferOutcome, TransferFailure?)
    ) async -> (AITransferOutcome, TrackedTransfer, TransferFailure?) {
        let handle = AICancelHandle()
        let tracked = registry.engine.transfers.track(description) { handle.cancel() }
        // The priority of user transfers, not of the server request that asked.
        let task = Task(priority: .userInitiated) { await work(tracked) }
        handle.task = task
        if tracked.isCancelledByUser { task.cancel() }
        var (outcome, cause) = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if tracked.isCancelledByUser {
            switch outcome {
            case .completed, .recoveryRequired: break
            default: outcome = .failed(.cancelledByUser)
            }
        }
        return (outcome, tracked, cause)
    }

    private func permit(_ watch: AIWatchSession, revision: UInt64) -> AITransferPermit {
        AITransferPermit { [registry] in registry.isCurrent(watch, revision: revision) }
    }

    private func requester(_ watch: AIWatchSession) -> TransferRequester {
        TransferRequester(sessionName: watch.hostLabel, sessionStarted: watch.startedAt)
    }

    private func shownLocalPath(_ path: String?, watch: AIWatchSession) async -> String? {
        guard let path else { return nil }
        return await registry.shownPath(path, watch: watch) ?? AIRedaction.marker
    }

    /// How the listed transfer ended.
    private func state(
        after outcome: AITransferOutcome, cause: TransferFailure?, backupName: String?, tracked: TrackedTransfer
    ) -> TransferState {
        switch outcome {
        case .completed(let bytes):
            .finished(TransferOutcome(transferredFiles: 1, transferredBytes: UInt64(max(bytes, 0))))
        case .recoveryRequired: .failed(.stopped(.replacementInterrupted(backupName: backupName ?? "")))
        case .stale: .failed(.stopped(.accessChanged))
        case .notFound: .failed(.stopped(.sessionEnded))
        case .failed(.cancelled), .failed(.cancelledByUser): .cancelled
        case .failed(.limitExceeded): .failed(.stopped(.tooLarge))
        case .failed(.localIO): .failed(.stopped(.localFile))
        case .failed: .failed(cause ?? .stopped(.sessionEnded))
        }
    }

    private static func cause(_ error: any Error) -> TransferFailure? {
        switch error {
        case let error as SFTPError: .sftp(error)
        case let error as SSHError: .connection(.ssh(error))
        default: nil
        }
    }

    private func performUpload(
        _ request: AIUploadRequest, source: any AIByteSource, watch: AIWatchSession, shown: String,
        tracked: TrackedTransfer
    ) async -> (AITransferOutcome, TransferFailure?) {
        let client: SFTPClient
        do {
            client = try await watch.command.openFiles()
        } catch {
            return (.failed(AISessionRegistry.category(error)), Self.cause(error))
        }
        defer { Task { await client.close() } }
        let counter = tracked.counter
        let permit = permit(watch, revision: request.revision)
        let pieces = AIReadAhead(source)
        tracked.started()
        do {
            let uploaded = try await client.upload(
                to: SFTPPath(request.remotePath),
                willPublish: { @MainActor size in
                    if let expected = request.byteCount, expected != Int64(size) { throw AITransferStop.failed(.localIO) }
                    guard self.registry.isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                },
                didWrite: { counter.advance($0) },
                from: { maximumLength in
                    try await permit.check()
                    let chunk = try await pieces.read(maxLength: maximumLength)
                    if !chunk.isEmpty { try await permit.check() }
                    return chunk
                })
            await watch.feed.push(AITerminalLines.noticeLine("\u{2191} \(shown)"))
            return (.completed(bytes: Int64(uploaded.bytes)), nil)
        } catch AITransferStop.stale {
            return (.stale, nil)
        } catch AITransferStop.failed(let failure) {
            return (.failed(failure), nil)
        } catch SFTPError.replacementRecoveryRequired(let backup) {
            return (.recoveryRequired(backupPath: backup.string), nil)
        } catch {
            return (.failed(Task.isCancelled ? .cancelled : AISessionRegistry.category(error)), Self.cause(error))
        }
    }

    private func performDownload(
        _ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession, shown: String,
        tracked: TrackedTransfer
    ) async -> (AITransferOutcome, TransferFailure?) {
        let client: SFTPClient
        do {
            client = try await watch.command.openFiles()
        } catch {
            return (.failed(AISessionRegistry.category(error)), Self.cause(error))
        }
        defer { Task { await client.close() } }
        let counter = tracked.counter
        let permit = permit(watch, revision: request.revision)
        let pieces = AIWriteBehind(sink)
        do {
            let bytes = try await client.download(
                remotePath: SFTPPath(request.remotePath),
                willStart: { @MainActor size in
                    if let limit = sink.maximumByteCount, let size, size > UInt64(max(limit, 0)) {
                        throw AITransferStop.failed(.limitExceeded)
                    }
                    if let size { counter.setTotal(size) }
                    tracked.started()
                },
                willRead: { try await permit.check() },
                into: { chunk in
                    try await permit.check()
                    try await pieces.write(chunk)
                    counter.advance(chunk.count)
                })
            try await permit.check()
            try await pieces.flush()
            guard registry.isCurrent(watch, revision: request.revision) else { return (.stale, nil) }
            await watch.feed.push(AITerminalLines.noticeLine("\u{2193} \(shown)"))
            return (.completed(bytes: Int64(bytes)), nil)
        } catch AITransferStop.stale {
            return (.stale, nil)
        } catch AITransferStop.failed(let failure) {
            return (.failed(failure), nil)
        } catch {
            return (.failed(Task.isCancelled ? .cancelled : AISessionRegistry.category(error)), Self.cause(error))
        }
    }

    /// The file name of `backup` with saved secrets replaced, also after the route changed.
    private func redactedName(of backup: String, watch: AIWatchSession) async -> String {
        let name = SFTPPath(backup).lastComponent.string
        if let shown = await registry.shownPath(name, watch: watch) { return shown }
        return AIRedaction.redact(name, secrets: await AIRoutePin.redactionValues(hostID: watch.hostID, hosts: registry.hosts))
    }

    private func finishTransfer(
        _ watch: AIWatchSession, entry: UUID, action: AIActivityEntry.Action, path: String,
        outcome: AITransferOutcome, backupName: String? = nil, mark: AIActivityRecorder.Mark
    ) {
        let duration = ContinuousClock.now - mark.clock
        let result: AIActivityEntry.Result
        switch outcome {
        case .completed(let bytes):
            watch.end(entry, outcome: .completed(bytes: bytes), duration: duration)
            result = .succeeded
        case .failed(let failure):
            watch.end(entry, outcome: .failed(failure), duration: duration)
            result = .failed(failure)
        case .recoveryRequired:
            watch.end(entry, outcome: .recoveryRequired(backupName: backupName ?? ""), duration: duration)
            result = .recoveryRequired(backupName: backupName ?? "")
        case .stale:
            watch.end(entry, outcome: .failed(.cancelled), duration: duration)
            result = .stale
        case .notFound:
            watch.end(entry, outcome: .failed(.unavailable), duration: duration)
            result = .notFound
        }
        registry.recorder.record(action, from: mark, hostID: watch.hostID, hostLabel: watch.hostLabel, detail: path, result: result)
    }

    func abandon(_ transfer: AIAbandonedTransfer) async {
        await logUnstarted(
            transfer.sessionID, transfer.direction, remotePath: transfer.remotePath, localPath: transfer.localPath,
            refusal: transfer.failure.map(AISessionRegistry.Refusal.failed) ?? .notFound, mark: registry.recorder.start())
    }

    private func logUnstarted(
        _ sessionID: UUID, _ direction: AIAbandonedTransfer.Direction, remotePath: String, localPath: String?,
        refusal: AISessionRegistry.Refusal, mark: AIActivityRecorder.Mark
    ) async {
        let former = registry.released.last { $0.session == sessionID }
        let hostID = registry.session(sessionID)?.hostID ?? former?.hostID
        var secrets: [String] = []
        if let hostID { secrets = await AIRoutePin.redactionValues(hostID: hostID, hosts: registry.hosts) }
        let remote = AIRedaction.redact(remotePath, secrets: secrets)
        let local = localPath.map { AIRedaction.redact($0, secrets: secrets) }
        let watch = registry.session(sessionID)
        let result: AIActivityEntry.Result
        let shown: AIServiceFailure
        switch refusal {
        case .notFound:
            shown = watch?.hasEnded == true ? .unreachable : .unavailable
            result = .failed(shown)
        case .stale:
            shown = .cancelled
            result = .stale
        case .failed(let failure):
            shown = failure
            result = .failed(failure)
        }
        let isUpload = direction == .upload
        if let watch {
            let entry = watch.begin(isUpload ? .upload : .download, text: remote, at: mark.date)
            watch.end(entry, outcome: .failed(shown), duration: ContinuousClock.now - mark.clock)
        }
        let detail = local.map { isUpload ? "\($0) -> \(remote)" : "\(remote) -> \($0)" } ?? remote
        registry.recorder.record(
            isUpload ? .upload : .download, from: mark, hostID: hostID,
            hostLabel: watch?.hostLabel ?? former?.hostLabel ?? "", detail: detail, result: result)
    }

    private func loggedPath(_ remote: String, local: String?, watch: AIWatchSession, localIsSource: Bool) async -> String {
        guard let local, let shownLocal = await registry.shownPath(local, watch: watch) else { return remote }
        return localIsSource ? "\(shownLocal) -> \(remote)" : "\(remote) -> \(shownLocal)"
    }
}

/// Lets the listed transfer stop the task that moves its data, which starts after it is listed.
@MainActor
private final class AICancelHandle {
    var task: Task<(AITransferOutcome, TransferFailure?), Never>?

    func cancel() { task?.cancel() }
}
