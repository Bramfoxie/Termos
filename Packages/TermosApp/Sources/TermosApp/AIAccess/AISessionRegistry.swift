import Foundation
import Observation
import TermosAI
import TermosSession
import TermosSFTP
import TermosSSH
import TermosStore
import TermosTerminal

/// One line of a watch tab's history.
public struct AITranscriptEntry: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable, Equatable {
        case command
        case upload
        case download
    }

    public enum Outcome: Sendable, Equatable {
        case running
        case exited(Int)
        case completed(bytes: Int64)
        /// A cancelled command whose stop on the server could not be confirmed, so it may still run.
        case stopUnconfirmed
        case failed(AIServiceFailure)
    }

    public let id: UUID
    public let kind: Kind
    /// The command or remote path, with saved secrets replaced.
    public let text: String
    public let startedAt: Date
    public internal(set) var duration: Duration?
    public internal(set) var outcome: Outcome
}

/// An agent session: its connection, the terminal its watch tab shows, and its history.
@MainActor
@Observable
public final class AIWatchSession: Identifiable {
    public nonisolated let id: UUID
    public let hostID: UUID
    public let owner: UUID
    public internal(set) var hostLabel: String
    public let command: CommandSession
    /// Read-only: typed keys are dropped.
    public let terminal: TerminalSession
    public internal(set) var transcript: [AITranscriptEntry] = []
    public internal(set) var runningCount = 0
    /// While true the agent's commands and transfers are refused.
    public internal(set) var isTakenOver = false
    public let startedAt: Date
    /// The window whose tab strip shows the watch tab; nil while the tab is hidden.
    public internal(set) var windowID: UUID?

    @ObservationIgnored let feed: AIWatchFeed
    @ObservationIgnored let gate = AISerialGate()
    @ObservationIgnored var operations: [UUID: () -> Void] = [:]
    @ObservationIgnored var policyRevision: UInt64?
    @ObservationIgnored var authorityRevision: UInt64 = 0
    /// The route the agent was admitted to. Set before the connection starts.
    @ObservationIgnored var pin: AIRoutePin?
    /// Order in which sessions lost their connection, for dropping the oldest ended ones.
    @ObservationIgnored var endedSequence: UInt64?
    /// The platform and OS name the connection reported once it was up.
    @ObservationIgnored var platform: PlatformReport?

    init(id: UUID, hostID: UUID, hostLabel: String, owner: UUID, command: CommandSession, terminal: TerminalSession,
         feed: AIWatchFeed, startedAt: Date) {
        self.id = id
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.owner = owner
        self.command = command
        self.terminal = terminal
        self.feed = feed
        self.startedAt = startedAt
    }

    public var state: CommandSessionState { command.state }
    public var isRunning: Bool { runningCount > 0 }
    /// The connection ended. The session stays listed with its terminal and transcript until
    /// the user closes its tab or stops it.
    public var hasEnded: Bool { endedSequence != nil || !command.state.isOpen }

    func begin(_ kind: AITranscriptEntry.Kind, text: String, at date: Date) -> UUID {
        let entry = AITranscriptEntry(id: UUID(), kind: kind, text: text, startedAt: date, duration: nil, outcome: .running)
        transcript.append(entry)
        if transcript.count > 1000 { transcript.removeFirst(transcript.count - 1000) }
        runningCount += 1
        return entry.id
    }

    func end(_ id: UUID, outcome: AITranscriptEntry.Outcome, duration: Duration) {
        runningCount = max(0, runningCount - 1)
        guard let index = transcript.firstIndex(where: { $0.id == id }) else { return }
        transcript[index].outcome = outcome
        transcript[index].duration = duration
    }

    func perform<Result: Sendable>(_ operation: @escaping @MainActor () async -> Result) async -> Result {
        let id = UUID()
        let task = Task { await operation() }
        operations[id] = { task.cancel() }
        defer { operations[id] = nil }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func cancelOperations() {
        for cancel in operations.values { cancel() }
        command.cancelCommands()
    }
}

/// Runs one agent command at a time per session, in call order.
@MainActor
final class AISerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// Redacts each output stream on its own, then sends the result to the agent's sink and the
/// watch tab in one order. A secret split by a chunk of the other stream is still matched.
private actor AIOutputFanout {
    private let sink: any AIOutputSink
    private let feed: AIWatchFeed
    private var forAgent: [CommandOutputStream: AIStreamRedactor]
    private var forWatch: [CommandOutputStream: AIStreamRedactor]

    init(sink: any AIOutputSink, feed: AIWatchFeed, secrets: [String]) {
        self.sink = sink
        self.feed = feed
        let agent = AIStreamRedactor(secrets: secrets, replacement: AIStreamRedactor.agentReplacement)
        let watch = AIStreamRedactor(secrets: secrets)
        forAgent = [.stdout: agent, .stderr: agent]
        forWatch = [.stdout: watch, .stderr: watch]
    }

    func write(_ chunk: Data, from stream: CommandOutputStream) async {
        guard let agent = forAgent[stream]?.feed(chunk), let watch = forWatch[stream]?.feed(chunk) else { return }
        await emit(agent: agent, watch: watch)
    }

    func finish() async {
        for stream in [CommandOutputStream.stdout, .stderr] {
            guard let agent = forAgent[stream]?.finish(), let watch = forWatch[stream]?.finish() else { continue }
            await emit(agent: agent, watch: watch)
        }
    }

    private func emit(agent: Data, watch: Data) async {
        if !agent.isEmpty { sink.write(agent) }
        if !watch.isEmpty { await feed.push(watch) }
    }
}

/// Agent sessions and transfers on the app's SSH engine.
///
/// Sessions use the shared connection pool, so the user's host key and credential rules
/// apply: a changed host key fails the connection, and an unknown key or a missing secret
/// waits for the user in the session's watch tab and on the agents screen.
@MainActor
@Observable
public final class AISessionRegistry: AISessionService, AITransferService {
    public private(set) var sessions: [AIWatchSession] = []

    @ObservationIgnored let engine: SessionEngine
    @ObservationIgnored let hosts: any HostRepository
    @ObservationIgnored let defaults: AIPolicyDefaults
    @ObservationIgnored let recorder: AIActivityRecorder
    @ObservationIgnored let ledger = AIHostLedger()
    @ObservationIgnored private var sequence: UInt64 = 0
    /// Ended sessions kept with their terminals. Past it the oldest ended session is released.
    @ObservationIgnored var endedLimit = 20
    @ObservationIgnored private var endedCount: UInt64 = 0
    /// The hosts of released sessions, so a late transfer on one is logged under its host.
    @ObservationIgnored private var released: [(session: UUID, hostID: UUID, hostLabel: String)] = []
    @ObservationIgnored let makeTerminal: (HostSnapshot, AIWatchFeed) -> TerminalSession
    @ObservationIgnored let now: () -> Date
    /// Ends the approvals and session grants of a host.
    @ObservationIgnored var onRevokeHost: ((UUID) -> Void)?
    /// Ends the approvals and grants of a session.
    @ObservationIgnored var onSessionEnded: ((UUID) -> Void)?
    /// A session opened; the flag says whether the host shows watch tabs.
    @ObservationIgnored var onOpened: ((AIWatchSession, Bool) -> Void)?
    /// The connection of a session waits for the user.
    @ObservationIgnored var onPrompt: ((AIWatchSession, SessionPrompt) -> Void)?

    init(
        engine: SessionEngine, hosts: any HostRepository, defaults: AIPolicyDefaults, recorder: AIActivityRecorder,
        now: @escaping () -> Date = { Date() },
        makeTerminal: @escaping (HostSnapshot, AIWatchFeed) -> TerminalSession
    ) {
        self.engine = engine
        self.hosts = hosts
        self.defaults = defaults
        self.recorder = recorder
        self.now = now
        self.makeTerminal = makeTerminal
    }

    public func session(_ id: UUID) -> AIWatchSession? {
        sessions.first { $0.id == id }
    }

    /// Sessions that wait for the user to answer a connection question.
    public var waitingSessions: [AIWatchSession] {
        sessions.filter { if case .waitingForUser = $0.state { true } else { false } }
    }

    public func connect(hostID: UUID, owner: UUID) async -> AIConnectOutcome {
        let mark = recorder.start()
        guard let host = await visibleHost(hostID) else { return .hostNotFound }
        let id = UUID()
        let hosts = self.hosts
        let command = engine.commandSession(for: .host(hostID), id: id) { [weak self] route in
            guard let pin = await AIRoutePin.current(hostID, hosts: hosts), pin.matches(route),
                  let watch = self?.session(id) else { return false }
            watch.pin = pin
            return true
        }
        let feed = AIWatchFeed()
        let watch = AIWatchSession(
            id: id, hostID: hostID, hostLabel: host.label, owner: owner, command: command,
            terminal: makeTerminal(host, feed), feed: feed, startedAt: now())
        sessions.append(watch)
        _ = ledger.observe(hostID, visible: true, policy: AIPolicy.commandPolicy(host, defaults: defaults))
        onOpened?(watch, AIPolicy.showsTab(host, defaults: defaults))
        followPrompts(watch)
        do {
            try await command.connect()
        } catch {
            let failure = Self.category(error)
            recorder.record(.connect, from: mark, hostID: hostID, hostLabel: host.label, result: .failed(failure))
            if session(id) != nil {
                await watch.feed.push(Self.noticeLine(Self.failureText))
                end(watch, notify: true)
            }
            return .failed(failure)
        }
        command.onLost = { [weak self] lost in self?.connectionLost(lost.id) }
        watch.platform = await command.platformReport()
        guard session(id) != nil, await admittedHost(watch) != nil, session(id) != nil else {
            end(watch, notify: true)
            recorder.record(.connect, from: mark, hostID: hostID, hostLabel: host.label, result: .notFound)
            return .hostNotFound
        }
        recorder.record(.connect, from: mark, hostID: hostID, hostLabel: host.label, result: .succeeded)
        return .connected(info(watch))
    }

    public func authority(for sessionID: UUID) async -> AISessionAuthority? {
        guard let watch = session(sessionID), watch.state == .connected else { return nil }
        guard let host = await admittedHost(watch) else { return nil }
        guard session(sessionID) != nil, watch.state == .connected else { return nil }
        watch.hostLabel = host.label
        let policy = AIPolicy.commandPolicy(host, defaults: defaults)
        let revision = ledger.observe(host.id, visible: true, policy: policy).revision
        synchronize(watch, policyRevision: revision)
        return AISessionAuthority(
            session: info(watch), policy: policy, revision: watch.authorityRevision,
            offersSudoPriming: watch.command.route?.target.identityKind == .password,
            autoRunPrimesSudo: true, autoRunTransfersLocalFiles: true)
    }

    public func run(
        _ request: AIRunRequest, makeOutput: @Sendable (AICredentialSnapshot) -> any AIOutputSink
    ) async -> AIRunOutcome {
        guard let watch = session(request.sessionID) else { return .notFound }
        return await withoutActuallyEscaping(makeOutput) { output in
            await watch.perform { await self.run(request, watch: watch, makeOutput: output) }
        }
    }

    private func run(
        _ request: AIRunRequest, watch: AIWatchSession,
        makeOutput: @Sendable (AICredentialSnapshot) -> any AIOutputSink
    ) async -> AIRunOutcome {
        await watch.gate.acquire()
        defer { watch.gate.release() }
        let mark = recorder.start()
        if let refusal = await check(watch, revision: request.revision) {
            switch refusal {
            case .notFound: return .notFound
            case .stale: return .stale
            case .failed(let failure): return .failed(failure)
            }
        }
        // Read once: the redaction values and the sudo password of this run come from the
        // same read of the store, checked against the route the session was admitted to.
        let secrets: [HostConnectionSecrets]
        switch await pinnedSecrets(watch) {
        case .some(.some(let read)): secrets = read
        case .some(.none): return .notFound
        case .none: return .failed(.unavailable)
        }
        guard isCurrent(watch, revision: request.revision) else { return .stale }
        let password = secrets.first?.password.flatMap { $0.isEmpty ? nil : $0 }
        let redaction = AIRoutePin.redactionValues(secrets)
        let sink = makeOutput(AICredentialSnapshot(redactionValues: redaction))
        let sudoPassword = request.primesSudo ? password : nil
        let shown = AIRedaction.redact(request.command, secrets: redaction)
        let entry = watch.begin(.command, text: shown, at: mark.date)
        await watch.feed.push(Self.promptLine(shown))
        let fanout = AIOutputFanout(sink: sink, feed: watch.feed, secrets: redaction)
        let outcome: AIRunOutcome
        var stopUnconfirmed = false
        do {
            try Task.checkCancellation()
            let status = try await watch.command.run(request.command, sudoPassword: sudoPassword) { stream, chunk in
                guard !Task.isCancelled else { return }
                await fanout.write(chunk, from: stream)
            }
            await fanout.finish()
            outcome = isCurrent(watch, revision: request.revision) ? .finished(exitCode: Int(status)) : .stale
        } catch CommandFailure.stopUnconfirmed {
            await fanout.finish()
            stopUnconfirmed = true
            outcome = .failed(.cancelled)
        } catch {
            await fanout.finish()
            outcome = .failed(Task.isCancelled ? .cancelled : Self.category(error))
        }
        let duration = ContinuousClock.now - mark.clock
        switch outcome {
        case .finished(let code):
            let status = code ?? 0
            watch.end(entry, outcome: .exited(status), duration: duration)
            if status != 0 { await watch.feed.push(Self.statusLine(status)) }
            recorder.record(.command, from: mark, hostID: watch.hostID, hostLabel: watch.hostLabel, detail: shown,
                            result: status == 0 ? .succeeded : .exited(status))
        case .failed where stopUnconfirmed:
            watch.end(entry, outcome: .stopUnconfirmed, duration: duration)
            recorder.record(.command, from: mark, hostID: watch.hostID, hostLabel: watch.hostLabel, detail: shown,
                            result: .stopUnconfirmed)
        case .failed(let failure):
            watch.end(entry, outcome: .failed(failure), duration: duration)
            recorder.record(.command, from: mark, hostID: watch.hostID, hostLabel: watch.hostLabel, detail: shown,
                            result: .failed(failure))
        case .notFound, .stale:
            watch.end(entry, outcome: .failed(.cancelled), duration: duration)
        }
        return outcome
    }

    public func disconnect(sessionID: UUID) async -> Bool {
        guard let watch = session(sessionID) else { return false }
        let mark = recorder.start()
        guard await visibleHost(watch.hostID) != nil, session(sessionID) != nil else { return false }
        end(watch, notify: false)
        recorder.record(.disconnect, from: mark, hostID: watch.hostID, hostLabel: watch.hostLabel, result: .succeeded)
        return true
    }

    public func listSessions() async -> [AISessionInfo] {
        guard let all = try? await hosts.list(folderID: nil) else { return [] }
        let visible = Set(all.filter(\.aiVisible).map(\.id))
        return sessions.filter { visible.contains($0.hostID) && $0.state.isOpen }.map(info)
    }

    /// Logs an operation the user rejected. A rejected operation never reaches `run` or a transfer.
    func recordRejected(_ operation: AIOperation, hostLabel: String, presentedAt: Date) async {
        let redaction = await AIRoutePin.redactionValues(hostID: operation.hostID, hosts: hosts)
        let action: AIActivityEntry.Action
        let text: String
        switch operation.kind {
        case .command(let command): (action, text) = (.command, command)
        case .upload(let path, _): (action, text) = (.upload, path)
        case .download(let path, _): (action, text) = (.download, path)
        }
        let detail = AIRedaction.redact(text, secrets: redaction)
        recorder.record(
            action, from: AIActivityRecorder.Mark(date: presentedAt, clock: .now), hostID: operation.hostID,
            hostLabel: hostLabel, detail: detail, result: .rejected)
    }

    public func disconnectOwned(by owner: UUID) async {
        for watch in sessions where watch.owner == owner {
            end(watch, notify: false)
        }
    }

    public func upload(_ request: AIUploadRequest, source: any AIByteSource) async -> AITransferOutcome {
        guard let watch = session(request.sessionID) else {
            await abandon(AIAbandonedTransfer(
                sessionID: request.sessionID, direction: .upload, remotePath: request.remotePath,
                localPath: request.localPath, failure: nil))
            return .notFound
        }
        return await watch.perform { await self.upload(request, source: source, watch: watch) }
    }

    private func upload(_ request: AIUploadRequest, source: any AIByteSource, watch: AIWatchSession) async -> AITransferOutcome {
        let mark = recorder.start()
        if let refusal = await check(watch, revision: request.revision) {
            await logUnstarted(
                request.sessionID, .upload, remotePath: request.remotePath, localPath: request.localPath,
                refusal: refusal, mark: mark)
            return refusal.transfer
        }
        guard let shown = await shownPath(request.remotePath, watch: watch) else {
            await logUnstarted(
                request.sessionID, .upload, remotePath: request.remotePath, localPath: request.localPath,
                refusal: .notFound, mark: mark)
            return .notFound
        }
        let entry = watch.begin(.upload, text: shown, at: mark.date)
        let outcome = await performUpload(request, source: source, watch: watch, shown: shown)
        let logged = await loggedPath(shown, local: request.localPath, watch: watch, localIsSource: true)
        finishTransfer(watch, entry: entry, action: .upload, path: logged, outcome: outcome, mark: mark)
        return outcome
    }

    public func download(_ request: AIDownloadRequest, sink: any AIByteSink) async -> AITransferOutcome {
        guard let watch = session(request.sessionID) else {
            await abandon(AIAbandonedTransfer(
                sessionID: request.sessionID, direction: .download, remotePath: request.remotePath,
                localPath: request.localPath, failure: nil))
            return .notFound
        }
        return await watch.perform { await self.download(request, sink: sink, watch: watch) }
    }

    private func download(_ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession) async -> AITransferOutcome {
        let mark = recorder.start()
        if let refusal = await check(watch, revision: request.revision) {
            await logUnstarted(
                request.sessionID, .download, remotePath: request.remotePath, localPath: request.localPath,
                refusal: refusal, mark: mark)
            return refusal.transfer
        }
        guard let shown = await shownPath(request.remotePath, watch: watch) else {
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
            return .failed(Self.category(error))
        }
        defer { Task { await client.close() } }
        let target = SFTPPath(request.remotePath)
        guard !target.lastComponent.isEmpty, target.lastComponent.string != "/" else { return .failed(.remoteRejected) }
        let staging = target.parent.appending(".\(target.lastComponent.string).termos-\(UUID().uuidString.prefix(8)).part")
        let handle: SFTPHandle
        do {
            handle = try await client.open(
                staging, flags: [.write, .create, .exclusive], attributes: SFTPAttributes(permissions: 0o600))
        } catch {
            return .failed(Self.category(error))
        }
        var offset: UInt64 = 0
        var open = true
        do {
            while true {
                try Task.checkCancellation()
                guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                let chunk: Data
                do {
                    chunk = try await source.read(maxLength: 255 * 1024)
                } catch {
                    throw AITransferStop.failed(error)
                }
                if chunk.isEmpty { break }
                guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                try await client.write(handle, offset: offset, data: chunk)
                offset += UInt64(chunk.count)
            }
            open = false
            try await client.closeHandle(handle)
            if let expected = request.byteCount, expected != Int64(offset) { throw AITransferStop.failed(.localIO) }
            guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
            let existing = try? await client.stat(target)
            try await client.setStat(staging, attributes: SFTPAttributes(permissions: existing?.permissions.map { $0 & 0o7777 } ?? 0o644))
            guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
            try await client.rename(staging, to: target)
            await watch.feed.push(Self.noticeLine("\u{2191} \(shown)"))
            return .completed(bytes: Int64(offset))
        } catch {
            if open { try? await client.closeHandle(handle) }
            try? await client.remove(staging)
            switch error {
            case AITransferStop.stale: return .stale
            case AITransferStop.failed(let failure): return .failed(failure)
            default: return .failed(Task.isCancelled ? .cancelled : Self.category(error))
            }
        }
    }

    private func performDownload(
        _ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession, shown: String
    ) async -> AITransferOutcome {
        let client: SFTPClient
        do {
            client = try await watch.command.openFiles()
        } catch {
            return .failed(Self.category(error))
        }
        defer { Task { await client.close() } }
        let path = SFTPPath(request.remotePath)
        do {
            let attributes = try await client.stat(path)
            if attributes.isDirectory { return .failed(.remoteRejected) }
            if let limit = sink.maximumByteCount, let size = attributes.size, size > UInt64(max(limit, 0)) {
                return .failed(.limitExceeded)
            }
            let handle = try await client.open(path, flags: [.read])
            var offset: UInt64 = 0
            do {
                while true {
                    try Task.checkCancellation()
                    guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                    let chunk = try await client.read(handle, offset: offset, length: 255 * 1024)
                    if chunk.isEmpty { break }
                    guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
                    do {
                        try await sink.write(chunk)
                    } catch {
                        throw AITransferStop.failed(.limitExceeded)
                    }
                    offset += UInt64(chunk.count)
                }
            } catch {
                try? await client.closeHandle(handle)
                throw error
            }
            try? await client.closeHandle(handle)
            guard isCurrent(watch, revision: request.revision) else { throw AITransferStop.stale }
            await watch.feed.push(Self.noticeLine("\u{2193} \(shown)"))
            return .completed(bytes: Int64(offset))
        } catch AITransferStop.stale {
            return .stale
        } catch AITransferStop.failed(let failure) {
            return .failed(failure)
        } catch {
            return .failed(Task.isCancelled ? .cancelled : Self.category(error))
        }
    }

    private func finishTransfer(
        _ watch: AIWatchSession, entry: UUID, action: AIActivityEntry.Action, path: String,
        outcome: AITransferOutcome, mark: AIActivityRecorder.Mark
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
        case .stale:
            watch.end(entry, outcome: .failed(.cancelled), duration: duration)
            result = .stale
        case .notFound:
            watch.end(entry, outcome: .failed(.unavailable), duration: duration)
            result = .notFound
        }
        recorder.record(action, from: mark, hostID: watch.hostID, hostLabel: watch.hostLabel, detail: path, result: result)
    }

    public func abandon(_ transfer: AIAbandonedTransfer) async {
        await logUnstarted(
            transfer.sessionID, transfer.direction, remotePath: transfer.remotePath, localPath: transfer.localPath,
            refusal: transfer.failure.map(Refusal.failed) ?? .notFound, mark: recorder.start())
    }

    private func logUnstarted(
        _ sessionID: UUID, _ direction: AIAbandonedTransfer.Direction, remotePath: String, localPath: String?,
        refusal: Refusal, mark: AIActivityRecorder.Mark
    ) async {
        let former = released.last { $0.session == sessionID }
        let hostID = session(sessionID)?.hostID ?? former?.hostID
        var secrets: [String] = []
        if let hostID { secrets = await AIRoutePin.redactionValues(hostID: hostID, hosts: hosts) }
        let remote = AIRedaction.redact(remotePath, secrets: secrets)
        let local = localPath.map { AIRedaction.redact($0, secrets: secrets) }
        let watch = session(sessionID)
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
        recorder.record(
            isUpload ? .upload : .download, from: mark, hostID: hostID,
            hostLabel: watch?.hostLabel ?? former?.hostLabel ?? "", detail: detail, result: result)
    }

    /// The user stops an agent session from its tab or the agents screen.
    public func stop(_ id: UUID) {
        guard let watch = session(id) else { return }
        end(watch, notify: true)
    }

    /// The user takes over: the agent's commands are refused until `handBack`.
    public func takeOver(_ id: UUID) {
        guard let watch = session(id), !watch.isTakenOver else { return }
        watch.isTakenOver = true
        advanceAuthority(watch)
        watch.cancelOperations()
        onSessionEnded?(id)
    }

    public func handBack(_ id: UUID) {
        session(id)?.isTakenOver = false
    }

    /// Hides the watch tab and keeps the session. A session whose connection ended is released
    /// with its terminal instead.
    public func hideTab(_ id: UUID) {
        guard let watch = session(id) else { return }
        if watch.hasEnded {
            end(watch, notify: false)
        } else {
            watch.windowID = nil
        }
    }

    public func showTab(_ id: UUID, in window: UUID) {
        session(id)?.windowID = window
    }

    /// Moves the tabs of a closed window to `heir`, or hides them when no window is left.
    public func windowClosed(_ window: UUID, heir: UUID?) {
        for watch in sessions where watch.windowID == window { watch.windowID = heir }
    }

    /// Follows the store: closes the sessions of hosts that are no longer visible and ends
    /// grants of hosts whose command policy changed.
    func refresh(hosts snapshot: [HostSnapshot]) {
        let byID = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let tracked = Set(sessions.map(\.hostID)).union(ledger.knownHosts)
        for id in tracked {
            guard let host = byID[id], host.aiVisible else {
                hide(hostID: id)
                continue
            }
            let pin = AIRoutePin.make(id, in: snapshot)
            if pin == nil || sessions.contains(where: { $0.hostID == id && $0.pin != nil && $0.pin != pin }) {
                revokeRoute(id, current: pin)
                if pin == nil { continue }
            }
            if ledger.observe(id, visible: true, policy: AIPolicy.commandPolicy(host, defaults: defaults)).changed {
                onRevokeHost?(id)
            }
            for watch in sessions where watch.hostID == id { watch.hostLabel = host.label }
        }
    }

    /// Ends every session, for a server stop.
    func closeAll() {
        for watch in sessions { end(watch, notify: true) }
    }

    private enum Refusal {
        case notFound
        case stale
        case failed(AIServiceFailure)

        var transfer: AITransferOutcome {
            switch self {
            case .notFound: .notFound
            case .stale: .stale
            case .failed(let failure): .failed(failure)
            }
        }
    }

    /// Visibility and revision at the start of an operation.
    private func check(_ watch: AIWatchSession, revision: UInt64) async -> Refusal? {
        guard session(watch.id) != nil, watch.state == .connected else { return .notFound }
        guard let host = await admittedHost(watch) else { return .notFound }
        guard session(watch.id) != nil, watch.state == .connected else { return .notFound }
        let current = ledger.observe(host.id, visible: true, policy: AIPolicy.commandPolicy(host, defaults: defaults))
        if current.changed { onRevokeHost?(host.id) }
        if watch.isTakenOver { return .failed(.unavailable) }
        synchronize(watch, policyRevision: current.revision)
        guard watch.authorityRevision == revision else { return .stale }
        if Task.isCancelled { return .failed(.cancelled) }
        return nil
    }

    /// Without a store read: for checks between transfer chunks.
    private func isCurrent(_ watch: AIWatchSession, revision: UInt64) -> Bool {
        !Task.isCancelled && session(watch.id) != nil && watch.state == .connected && !watch.isTakenOver
            && watch.authorityRevision == revision && ledger.revision(of: watch.hostID) == watch.policyRevision
    }

    private func synchronize(_ watch: AIWatchSession, policyRevision: UInt64) {
        guard watch.policyRevision != policyRevision else { return }
        watch.policyRevision = policyRevision
        advanceAuthority(watch)
    }

    private func advanceAuthority(_ watch: AIWatchSession) {
        sequence &+= 1
        watch.authorityRevision = sequence
    }

    /// The target host while the session's route still matches its pin. A changed or hidden
    /// route ends the sessions admitted to the old one and revokes the host's approvals.
    private func admittedHost(_ watch: AIWatchSession) async -> HostSnapshot? {
        let read = await AIRoutePin.target(watch.hostID, hosts: hosts)
        guard session(watch.id) != nil else { return nil }
        guard let read, read.host.aiVisible, let pin = watch.pin, pin == read.pin else {
            revokeRoute(watch.hostID, current: read?.pin)
            return nil
        }
        return read.host
    }

    /// Secrets of every hop of the pinned route; `.some(nil)` when the route changed, nil when
    /// the store could not be read.
    private func pinnedSecrets(_ watch: AIWatchSession) async -> [HostConnectionSecrets]?? {
        guard let pin = watch.pin else { return .some(nil) }
        let read: (HostSnapshot, [HostConnectionSecrets])?
        do {
            read = try await AIRoutePin.secrets(pin, hosts: hosts)
        } catch {
            return nil
        }
        guard let read else {
            revokeRoute(watch.hostID, current: await AIRoutePin.current(watch.hostID, hosts: hosts))
            return .some(nil)
        }
        return .some(read.1)
    }

    /// `path` with saved secrets of the route replaced, or nil when the route changed.
    private func shownPath(_ path: String, watch: AIWatchSession) async -> String? {
        switch await pinnedSecrets(watch) {
        case .some(.some(let secrets)): AIRedaction.redact(path, secrets: AIRoutePin.redactionValues(secrets))
        case .some(.none): nil
        case .none: path
        }
    }

    private func loggedPath(_ remote: String, local: String?, watch: AIWatchSession, localIsSource: Bool) async -> String {
        guard let local, let shownLocal = await shownPath(local, watch: watch) else { return remote }
        return localIsSource ? "\(shownLocal) -> \(remote)" : "\(remote) -> \(shownLocal)"
    }

    private func revokeRoute(_ hostID: UUID, current: AIRoutePin?) {
        guard let current else {
            hide(hostID: hostID)
            return
        }
        let stale = sessions.filter { $0.hostID == hostID && $0.pin != nil && $0.pin != current }
        for watch in stale { end(watch, notify: true) }
        if !stale.isEmpty { onRevokeHost?(hostID) }
    }

    private func visibleHost(_ id: UUID) async -> HostSnapshot? {
        guard let host = try? await hosts.get(id), host.aiVisible else { return nil }
        return host
    }

    private func hide(hostID: UUID) {
        for watch in sessions where watch.hostID == hostID { end(watch, notify: true) }
        if ledger.forget(hostID) { onRevokeHost?(hostID) }
    }

    private func end(_ watch: AIWatchSession, notify: Bool) {
        guard let index = sessions.firstIndex(where: { $0 === watch }) else { return }
        sessions.remove(at: index)
        released.append((watch.id, watch.hostID, watch.hostLabel))
        if released.count > 100 { released.removeFirst() }
        watch.cancelOperations()
        watch.command.close()
        watch.feed.close()
        watch.terminal.dispose()
        if notify { onSessionEnded?(watch.id) }
    }

    private func connectionLost(_ id: UUID) {
        guard let watch = session(id) else { return }
        watch.cancelOperations()
        endedCount += 1
        watch.endedSequence = endedCount
        Task { await watch.feed.push(Self.noticeLine(Self.failureText)) }
        onSessionEnded?(id)
        let ended = sessions.filter(\.hasEnded).sorted { ($0.endedSequence ?? 0) < ($1.endedSequence ?? 0) }
        for watch in ended.prefix(max(0, ended.count - endedLimit)) { end(watch, notify: false) }
    }

    private func followPrompts(_ watch: AIWatchSession) {
        withObservationTracking {
            _ = watch.command.state
        } onChange: { [weak self, weak watch] in
            Task { @MainActor [weak self, weak watch] in
                guard let self, let watch, self.session(watch.id) != nil else { return }
                if case .waitingForUser(let prompt) = watch.command.state { self.onPrompt?(watch, prompt) }
                if watch.command.state.isOpen, watch.command.state != .connected { self.followPrompts(watch) }
            }
        }
    }

    private func info(_ watch: AIWatchSession) -> AISessionInfo {
        let state: String = switch watch.state {
        case .idle, .connecting: "connecting"
        case .waitingForUser: "waiting_for_user"
        case .connected: "connected"
        case .closed: "closed"
        case .failed: "failed"
        }
        return AISessionInfo(
            id: watch.id, hostID: watch.hostID, hostLabel: watch.hostLabel, state: state,
            platform: AIRemotePlatform(watch.platform?.platform), operatingSystem: watch.platform?.osName)
    }

    static func category(_ error: any Error) -> AIServiceFailure {
        switch error {
        case is CancellationError: return .cancelled
        case let failure as CommandFailure:
            switch failure {
            case .shellUnavailable: return .remoteRejected
            case .sudoUnsupported: return .sudoUnsupported
            case .stopUnconfirmed: return .cancelled
            }
        case let failure as SessionFailure:
            switch failure {
            case .ssh(let error), .reconnectGaveUp(let error): return category(ssh: error)
            case .hostNotFound, .jumpLoop, .secretsUnavailable, .secretAccessDenied: return .unavailable
            }
        case let error as SSHError: return category(ssh: error)
        case let error as SFTPError:
            switch error {
            case .timedOut: return .timedOut
            case .connectionLost, .closed: return .unreachable
            case .localFailure: return .localIO
            default: return .remoteRejected
            }
        default: return .unavailable
        }
    }

    static func category(ssh error: SSHError) -> AIServiceFailure {
        switch error {
        case .hostKeyRejected, .hostKeyChanged, .invalidTrustStore, .trustChangedDuringConnect: .hostKeyRejected
        case .authenticationFailed, .tooManyAuthenticationFailures, .authenticationMethodsUnsupported, .keyLoadFailed,
             .agentUnavailable: .authenticationFailed
        case .connectionRefused, .dnsFailure, .connectionClosed, .networkUnreachable, .proxyFailed, .connectionLost: .unreachable
        case .timedOut: .timedOut
        case .cancelled: .cancelled
        case .sessionFailed, .forwardFailed, .localPortInUse: .remoteRejected
        default: .unavailable
        }
    }

    static let failureText = "-- disconnected --"

    static func promptLine(_ command: String) -> Data {
        let clean = String(String.UnicodeScalarView(command.unicodeScalars.map { $0.value < 0x20 && $0 != "\n" ? "\u{FFFD}" : $0 }))
        return Data("\u{1B}[0m\u{1B}[35m$\u{1B}[0m \u{1B}[1m\(clean)\u{1B}[0m\n".utf8)
    }

    static func statusLine(_ status: Int) -> Data {
        Data("\u{1B}[31m\u{2717} \(status)\u{1B}[0m\n".utf8)
    }

    static func noticeLine(_ text: String) -> Data {
        Data("\u{1B}[36m\(text)\u{1B}[0m\n".utf8)
    }
}

private enum AITransferStop: Error {
    case stale
    case failed(AIServiceFailure)
}
