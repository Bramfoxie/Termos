import Foundation
import TermosStore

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
public final class PlaceholderAIAccessController: AIAccessController {
    public init() {}
    public var serverState: AIServerState { .stopped }
    public var agents: [ConnectedAgent] { [] }
    public func configurationChanged(enabled: Bool, port: Int) async {}
}
