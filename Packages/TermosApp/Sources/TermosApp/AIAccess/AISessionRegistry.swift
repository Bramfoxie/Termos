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

/// Sends command output to the agent's sink and, redacted, to the watch tab, in one order.
private actor AIOutputFanout {
    private let sink: any AIOutputSink
    private let feed: AIWatchFeed
    private var redactor: AIStreamRedactor

    init(sink: any AIOutputSink, feed: AIWatchFeed, secrets: [String]) {
        self.sink = sink
        self.feed = feed
        redactor = AIStreamRedactor(secrets: secrets)
    }

    func write(_ chunk: Data) async {
        sink.write(chunk)
        let shown = redactor.feed(chunk)
        await feed.push(shown)
    }

    func finish() async {
        await feed.push(redactor.finish())
    }
}

/// Agent sessions and transfers on the app's SSH engine.
///
/// Sessions use the shared connection pool, so the user's host key and credential rules
/// apply: a changed host key fails the connection, and an unknown key or a missing secret
/// waits for the user in the session's watch tab and on the AI access screen.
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
        let command = engine.commandSession(for: .host(hostID), id: id)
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
        guard session(id) != nil, await visibleHost(hostID) != nil, session(id) != nil else {
            end(watch, notify: true)
            recorder.record(.connect, from: mark, hostID: hostID, hostLabel: host.label, result: .notFound)
            return .hostNotFound
        }
        recorder.record(.connect, from: mark, hostID: hostID, hostLabel: host.label, result: .succeeded)
        return .connected(info(watch))
    }

    public func authority(for sessionID: UUID) async -> AISessionAuthority? {
        guard let watch = session(sessionID), watch.state == .connected else { return nil }
        guard let host = await visibleHost(watch.hostID) else {
            hide(hostID: watch.hostID)
            return nil
        }
        guard session(sessionID) != nil, watch.state == .connected else { return nil }
        watch.hostLabel = host.label
        let policy = AIPolicy.commandPolicy(host, defaults: defaults)
        let revision = ledger.observe(host.id, visible: true, policy: policy).revision
        synchronize(watch, policyRevision: revision)
        return AISessionAuthority(session: info(watch), policy: policy, revision: watch.authorityRevision)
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
        // same read of the store.
        let secrets: HostConnectionSecrets
        do {
            secrets = try await hosts.connectionSecrets(for: watch.hostID)
        } catch {
            return .failed(.unavailable)
        }
        guard isCurrent(watch, revision: request.revision) else { return .stale }
        let password = secrets.password.flatMap { $0.isEmpty ? nil : $0 }
        let redaction = [secrets.password, secrets.passphrase].compactMap { $0 }.filter { !$0.isEmpty }
        let sink = makeOutput(AICredentialSnapshot(redactionValues: redaction))
        let usesSudo = password != nil && Self.usesSudo(request.command)
        let line = usesSudo ? Self.primed(request.command) : request.command
        let stdin = usesSudo ? password.map { Data(($0 + "\n").utf8) } : nil
        let shown = AIRedaction.redact(request.command, secrets: redaction)
        let entry = watch.begin(.command, text: shown, at: mark.date)
        await watch.feed.push(Self.promptLine(shown))
        let fanout = AIOutputFanout(sink: sink, feed: watch.feed, secrets: redaction)
        let outcome: AIRunOutcome
        do {
            try Task.checkCancellation()
            let status = try await watch.command.run(line, stdin: stdin) { chunk in
                guard !Task.isCancelled else { return }
                await fanout.write(chunk)
            }
            await fanout.finish()
            outcome = isCurrent(watch, revision: request.revision) ? .finished(exitCode: Int(status)) : .stale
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
        let secrets = try? await hosts.connectionSecrets(for: operation.hostID)
        let redaction = [secrets?.password, secrets?.passphrase].compactMap { $0 }.filter { !$0.isEmpty }
        let action: AIActivityEntry.Action
        let detail: String
        switch operation.kind {
        case .command(let command): (action, detail) = (.command, AIRedaction.redact(command, secrets: redaction))
        case .upload(let path, _): (action, detail) = (.upload, path)
        case .download(let path, _): (action, detail) = (.download, path)
        }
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
        guard let watch = session(request.sessionID) else { return .notFound }
        return await watch.perform { await self.upload(request, source: source, watch: watch) }
    }

    private func upload(_ request: AIUploadRequest, source: any AIByteSource, watch: AIWatchSession) async -> AITransferOutcome {
        let mark = recorder.start()
        if let refusal = await check(watch, revision: request.revision) { return refusal.transfer }
        let entry = watch.begin(.upload, text: request.remotePath, at: mark.date)
        let outcome = await performUpload(request, source: source, watch: watch)
        finishTransfer(watch, entry: entry, action: .upload, path: request.remotePath, outcome: outcome, mark: mark)
        return outcome
    }

    public func download(_ request: AIDownloadRequest, sink: any AIByteSink) async -> AITransferOutcome {
        guard let watch = session(request.sessionID) else { return .notFound }
        return await watch.perform { await self.download(request, sink: sink, watch: watch) }
    }

    private func download(_ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession) async -> AITransferOutcome {
        let mark = recorder.start()
        if let refusal = await check(watch, revision: request.revision) { return refusal.transfer }
        let entry = watch.begin(.download, text: request.remotePath, at: mark.date)
        let outcome = await performDownload(request, sink: sink, watch: watch)
        finishTransfer(watch, entry: entry, action: .download, path: request.remotePath, outcome: outcome, mark: mark)
        return outcome
    }

    private func performUpload(_ request: AIUploadRequest, source: any AIByteSource, watch: AIWatchSession) async -> AITransferOutcome {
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
            await watch.feed.push(Self.noticeLine("\u{2191} \(request.remotePath)"))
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

    private func performDownload(_ request: AIDownloadRequest, sink: any AIByteSink, watch: AIWatchSession) async -> AITransferOutcome {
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
            await watch.feed.push(Self.noticeLine("\u{2193} \(request.remotePath)"))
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

    /// The user stops an agent session from its tab or the AI access screen.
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

    /// Hides the watch tab and keeps the session.
    public func hideTab(_ id: UUID) {
        session(id)?.windowID = nil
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
        guard let host = await visibleHost(watch.hostID) else {
            hide(hostID: watch.hostID)
            return .notFound
        }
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
        watch.cancelOperations()
        watch.command.close()
        watch.feed.close()
        watch.terminal.dispose()
        if notify { onSessionEnded?(watch.id) }
    }

    private func connectionLost(_ id: UUID) {
        guard let watch = session(id) else { return }
        watch.cancelOperations()
        Task { await watch.feed.push(Self.noticeLine(Self.failureText)) }
        onSessionEnded?(id)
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
        return AISessionInfo(id: watch.id, hostID: watch.hostID, hostLabel: watch.hostLabel, state: state)
    }

    /// True when the command calls sudo as a word, so paths and names that only contain the
    /// letters do not count. This only decides whether the password is offered on stdin.
    static func usesSudo(_ command: String) -> Bool {
        command.range(of: #"(^|[^\w/.-])sudo([^\w.-]|$)"#, options: .regularExpression) != nil
    }

    /// Primes sudo from stdin, then runs the command unchanged in a brace group of the same
    /// shell, so the primed timestamp covers every sudo inside it. Without a terminal sudo keys
    /// its timestamp by parent process, which a subshell would change.
    static func primed(_ command: String) -> String {
        "sudo -S -p '' -v 2>/dev/null\n{ \(command)\n}"
    }

    static func category(_ error: any Error) -> AIServiceFailure {
        switch error {
        case is CancellationError: return .cancelled
        case let failure as SessionFailure:
            switch failure {
            case .ssh(let error), .reconnectGaveUp(let error): return category(ssh: error)
            case .hostNotFound, .jumpLoop, .secretsUnavailable: return .unavailable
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
