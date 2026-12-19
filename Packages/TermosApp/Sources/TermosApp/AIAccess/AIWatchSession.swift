import Foundation
import Observation
import TermosAI
import TermosSession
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
        /// An interrupted replacement of a remote file. The old one may be kept under `backupName`.
        case recoveryRequired(backupName: String)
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
