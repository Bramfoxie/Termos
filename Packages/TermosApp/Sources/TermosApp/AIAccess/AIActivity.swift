import Foundation
import Observation
import TermosAI

/// One thing an agent did through the local server.
public struct AIActivityEntry: Identifiable, Equatable, Sendable {
    public enum Action: String, Sendable, Equatable, CaseIterable {
        case readHost
        case createHost
        case updateHost
        case deleteHost
        case moveHost
        case createGroup
        case deleteGroup
        case createForward
        case deleteForward
        case enableForward
        case disableForward
        case connect
        case disconnect
        case command
        case upload
        case download
    }

    public enum Result: Sendable, Equatable {
        case succeeded
        /// A command that ended with a nonzero status.
        case exited(Int)
        case notFound
        case rejected
        /// The host's settings changed between approval and the action.
        case stale
        /// A cancelled command whose stop on the server could not be confirmed, so it may still run.
        case stopUnconfirmed
        /// An interrupted replacement of a remote file. The old one may be kept under `backupName`.
        case recoveryRequired(backupName: String)
        case failed(AIServiceFailure)
    }

    public let id: UUID
    public let date: Date
    public let action: Action
    public let hostID: UUID?
    public let hostLabel: String
    /// The command, path or forward rules, with saved secrets replaced.
    public let detail: String
    public let result: Result
    public let duration: Duration

    public init(
        id: UUID = UUID(), date: Date, action: Action, hostID: UUID?, hostLabel: String, detail: String,
        result: Result, duration: Duration
    ) {
        self.id = id
        self.date = date
        self.action = action
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.detail = detail
        self.result = result
        self.duration = duration
    }
}

/// The agent actions of this run, newest first.
@MainActor
@Observable
public final class AIActivityLog {
    public static let capacity = 500

    public private(set) var entries: [AIActivityEntry] = []

    public init() {}

    public func append(_ entry: AIActivityEntry) {
        let index = entries.firstIndex { $0.date <= entry.date } ?? entries.endIndex
        entries.insert(entry, at: index)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
    }

    public func clear() { entries.removeAll() }
}

/// Measures an adapter call and posts its entry to the log. Usable from any isolation.
public struct AIActivityRecorder: Sendable {
    private let post: @Sendable (AIActivityEntry) -> Void
    private let now: @Sendable () -> Date

    public init(log: AIActivityLog, now: @escaping @Sendable () -> Date = { Date() }) {
        post = { entry in Task { @MainActor in log.append(entry) } }
        self.now = now
    }

    init(post: @escaping @Sendable (AIActivityEntry) -> Void, now: @escaping @Sendable () -> Date = { Date() }) {
        self.post = post
        self.now = now
    }

    func start() -> Mark { Mark(date: now(), clock: ContinuousClock.now) }

    func record(
        _ action: AIActivityEntry.Action, from mark: Mark, hostID: UUID?, hostLabel: String,
        detail: String = "", result: AIActivityEntry.Result
    ) {
        post(AIActivityEntry(
            date: mark.date, action: action, hostID: hostID, hostLabel: hostLabel, detail: detail,
            result: result, duration: ContinuousClock.now - mark.clock))
    }

    struct Mark: Sendable {
        let date: Date
        let clock: ContinuousClock.Instant
    }
}

/// Replaces every occurrence of the given secrets. Used for text shown to the user, such as
/// commands in the log and output in watch tabs.
enum AIRedaction {
    static let marker = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}"

    static func redact(_ text: String, secrets: [String]) -> String {
        var result = text
        for secret in secrets.filter({ !$0.isEmpty }).sorted(by: { $0.utf8.count > $1.utf8.count }) {
            result = result.replacingOccurrences(of: secret, with: marker)
        }
        return result
    }
}

/// Redacts a byte stream whose secrets may be split across chunks. Holds back at most the
/// longest secret less one byte until the next chunk or `finish()`.
struct AIStreamRedactor {
    private let secrets: [[UInt8]]
    private let longest: Int
    private var pending: [UInt8] = []
    private let replacement: [UInt8]
    static let replacement = Array(AIRedaction.marker.utf8)
    /// The marker agents see in place of a secret.
    static let agentReplacement = Array("[redacted]".utf8)

    init(secrets: [String], replacement: [UInt8] = AIStreamRedactor.replacement) {
        self.replacement = replacement
        let unique = Set(secrets.filter { !$0.isEmpty }.map { Array($0.utf8) })
        self.secrets = unique.sorted { $0.count > $1.count }
        longest = self.secrets.first?.count ?? 0
    }

    mutating func feed(_ chunk: Data) -> Data {
        guard longest > 0 else { return chunk }
        pending.append(contentsOf: chunk)
        return Data(drain(final: false))
    }

    mutating func finish() -> Data {
        Data(drain(final: true))
    }

    private mutating func drain(final: Bool) -> [UInt8] {
        var output: [UInt8] = []
        var index = 0
        while index < pending.count {
            let rest = pending[index...]
            if let secret = secrets.first(where: { rest.starts(with: $0) }) {
                output.append(contentsOf: replacement)
                index += secret.count
                continue
            }
            if !final, rest.count < longest, secrets.contains(where: { $0.count > rest.count && $0.starts(with: rest) }) {
                break
            }
            output.append(pending[index])
            index += 1
        }
        pending.removeFirst(index)
        return output
    }
}
