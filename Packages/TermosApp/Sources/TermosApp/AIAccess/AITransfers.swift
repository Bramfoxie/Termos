import Foundation
import TermosAI
import TermosSession
import TermosSFTP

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
        let outcome = await performUpload(request, source: source, watch: watch, shown: shown)
        var logged = await loggedPath(shown, local: request.localPath, watch: watch, localIsSource: true)
        var backupName: String?
        if case .recoveryRequired(let backup) = outcome {
            let name = await redactedName(of: backup, watch: watch)
            backupName = name
            logged += " (\(name))"
        }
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
        let outcome = await performDownload(request, sink: sink, watch: watch, shown: shown)
        let logged = await loggedPath(shown, local: request.localPath, watch: watch, localIsSource: false)
        finishTransfer(watch, entry: entry, action: .download, path: logged, outcome: outcome, mark: mark)
        return outcome
    }

    private func performUpload(
        _ request: AIUploadRequest, source: any AIByteSource, watch: AIWatchSession, shown: String
    ) async -> AITransferOutcome {
        let client: SFTPClient
        do {
            client = try await watch.command.openFiles()
        } catch {
            return .failed(AISessionRegistry.category(error))
        }
        defer { Task { await client.close() } }
        do {
            let uploaded = try await client.upload(
                to: SFTPPath(request.remotePath),
                willPublish: { @MainActor size in
                    if let expected = request.byteCount, expected != Int64(size) { throw AITransferStop.failed(.localIO) }
                    guard self.registry.isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                },
                from: { @MainActor maximumLength in
                    try Task.checkCancellation()
                    guard self.registry.isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                    let chunk: Data
                    do throws(AIServiceFailure) {
                        chunk = try await source.read(maxLength: maximumLength)
                    } catch {
                        throw AITransferStop.failed(error)
                    }
                    guard chunk.isEmpty || self.registry.isCurrent(watch, revision: request.revision) else {
                        throw AITransferStop.stale
                    }
                    return chunk
                })
            await watch.feed.push(AITerminalLines.noticeLine("\u{2191} \(shown)"))
            return .completed(bytes: Int64(uploaded.bytes))
        } catch AITransferStop.stale {
            return .stale
        } catch AITransferStop.failed(let failure) {
            return .failed(failure)
        } catch SFTPError.replacementRecoveryRequired(let backup) {
            return .recoveryRequired(backupPath: backup.string)
        } catch {
            return .failed(Task.isCancelled ? .cancelled : AISessionRegistry.category(error))
        }
    }

    private func performDownload(
        _ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession, shown: String
    ) async -> AITransferOutcome {
        let client: SFTPClient
        do {
            client = try await watch.command.openFiles()
        } catch {
            return .failed(AISessionRegistry.category(error))
        }
        defer { Task { await client.close() } }
        do {
            let bytes = try await client.download(
                remotePath: SFTPPath(request.remotePath),
                willStart: { @MainActor size in
                    if let limit = sink.maximumByteCount, let size, size > UInt64(max(limit, 0)) {
                        throw AITransferStop.failed(.limitExceeded)
                    }
                },
                willRead: { @MainActor in
                    try Task.checkCancellation()
                    guard self.registry.isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                },
                into: { @MainActor chunk in
                    guard self.registry.isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                    do {
                        try await sink.write(chunk)
                    } catch {
                        throw AITransferStop.failed(.limitExceeded)
                    }
                })
            guard registry.isCurrent(watch, revision: request.revision) else { return .stale }
            await watch.feed.push(AITerminalLines.noticeLine("\u{2193} \(shown)"))
            return .completed(bytes: Int64(bytes))
        } catch AITransferStop.stale {
            return .stale
        } catch AITransferStop.failed(let failure) {
            return .failed(failure)
        } catch {
            return .failed(Task.isCancelled ? .cancelled : AISessionRegistry.category(error))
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

private enum AITransferStop: Error {
    case stale
    case failed(AIServiceFailure)
}
