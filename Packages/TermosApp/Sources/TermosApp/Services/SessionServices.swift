import Foundation
import TermosStore

/// Where a session should connect: a saved host or an address typed into quick connect.
public enum SessionTarget: Sendable, Equatable {
    case host(UUID)
    case address(QuickConnectAddress)
}

public struct LiveSessionSummary: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var hostID: UUID?
    public var title: String
    public var startedAt: Date

    public init(id: UUID, hostID: UUID?, title: String, startedAt: Date) {
        self.id = id
        self.hostID = hostID
        self.title = title
        self.startedAt = startedAt
    }
}

public enum SessionServiceError: Error, Sendable, Equatable {
    /// The service is a placeholder and cannot do this yet.
    case unavailable
}

/// Opens terminal sessions. The terminal stage implements it with TermosSSH and TermosTerminal.
@MainActor
public protocol SessionLauncher: AnyObject {
    var liveSessions: [LiveSessionSummary] { get }
    func open(_ target: SessionTarget) async throws
}

public enum ForwardRuntimeState: Sendable, Equatable {
    case inactive
    case starting
    case active
    case failed(String)
}

/// Runs port forwards. The forwarding stage implements it; until then intent is only stored.
@MainActor
public protocol ForwardController: AnyObject {
    func state(of forward: UUID) -> ForwardRuntimeState
    /// Called after the stored intent of a forward changed.
    func intentChanged(_ forward: ForwardSnapshot) async
}

public struct TransferSummary: Sendable, Equatable, Identifiable {
    public enum Direction: Sendable, Equatable { case upload, download }

    public var id: UUID
    public var fileName: String
    public var hostID: UUID?
    public var direction: Direction
    /// 0...1, or nil while the size is unknown.
    public var progress: Double?

    public init(id: UUID, fileName: String, hostID: UUID?, direction: Direction, progress: Double?) {
        self.id = id
        self.fileName = fileName
        self.hostID = hostID
        self.direction = direction
        self.progress = progress
    }
}

/// Runs file transfers. The SFTP stage implements it.
@MainActor
public protocol TransferController: AnyObject {
    var transfers: [TransferSummary] { get }
}

public struct ConnectedAgent: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var hostID: UUID?
    public var needsApproval: Bool

    public init(id: UUID, name: String, hostID: UUID?, needsApproval: Bool) {
        self.id = id
        self.name = name
        self.hostID = hostID
        self.needsApproval = needsApproval
    }
}

public enum AIServerState: Sendable, Equatable {
    case stopped
    case running(port: Int)
    case failed(String)
}

/// The local MCP server for agents. The AI stage implements it with TermosAI.
@MainActor
public protocol AIAccessController: AnyObject {
    var serverState: AIServerState { get }
    var agents: [ConnectedAgent] { get }
    /// Called when the enable switch, port or token changes in settings.
    func configurationChanged(enabled: Bool, port: Int) async
}

@MainActor
public final class PlaceholderSessionLauncher: SessionLauncher {
    public private(set) var requested: [SessionTarget] = []
    public init() {}
    public var liveSessions: [LiveSessionSummary] { [] }
    public func open(_ target: SessionTarget) async throws {
        requested.append(target)
        throw SessionServiceError.unavailable
    }
}

@MainActor
public final class PlaceholderForwardController: ForwardController {
    public private(set) var intentChanges: [UUID] = []
    public init() {}
    public func state(of forward: UUID) -> ForwardRuntimeState { .inactive }
    public func intentChanged(_ forward: ForwardSnapshot) async { intentChanges.append(forward.id) }
}

@MainActor
public final class PlaceholderTransferController: TransferController {
    public init() {}
    public var transfers: [TransferSummary] { [] }
}

@MainActor
public final class PlaceholderAIAccessController: AIAccessController {
    public init() {}
    public var serverState: AIServerState { .stopped }
    public var agents: [ConnectedAgent] { [] }
    public func configurationChanged(enabled: Bool, port: Int) async {}
}
