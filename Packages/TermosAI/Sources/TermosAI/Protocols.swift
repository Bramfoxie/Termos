import Foundation

public protocol AIHostDirectory: Sendable {
    func listHosts() async throws -> [AIHost]
    func getHost(id: UUID) async throws -> AIHost?
    func createHost(_ draft: AINewHost) async throws -> AIHost
    func updateHost(id: UUID, edit: AIHostEdit) async throws -> AIHost?
    func deleteHost(id: UUID) async throws -> Bool
    func moveHost(id: UUID, groupID: UUID?) async throws -> AIHost?
}

public protocol AIGroupDirectory: Sendable {
    func listGroups() async throws -> [AIGroup]
    func createGroup(_ draft: AINewGroup) async throws -> AIGroup
    func deleteGroup(id: UUID) async throws -> Bool
}

public protocol AIForwardDirectory: Sendable {
    func listForwards() async throws -> [AIForward]
    func createForward(_ draft: AINewForward) async throws -> AIForward
    func deleteForward(id: UUID) async throws -> Bool
    func setForwardEnabled(id: UUID, enabled: Bool) async throws -> AIForward?
}

public protocol AISessionService: Sendable {
    func connect(hostID: UUID) async throws -> AISessionInfo
    func run(sessionID: UUID, command: String) async throws -> AICommandOutput
    func disconnect(sessionID: UUID) async throws
    func listSessions() async -> [AISessionInfo]
}

public protocol AITransferService: Sendable {
    func upload(sessionID: UUID, remotePath: String, contents: [UInt8]) async throws -> Int
    func download(sessionID: UUID, remotePath: String, maxBytes: Int?) async throws -> [UInt8]
}

public protocol AIApprovalGate: Sendable {
    func requestApproval(_ request: AIApprovalRequest) async -> AIApprovalDecision
}

public protocol AISecretRedactor: Sendable {
    func redact(_ text: String) -> String
}

public struct AIPassThroughRedactor: AISecretRedactor, Sendable {
    public init() {}
    public func redact(_ text: String) -> String { text }
}

public typealias AITokenProvider = @Sendable () -> String

public struct AIToolDependencies: Sendable {
    public let hosts: any AIHostDirectory
    public let groups: any AIGroupDirectory
    public let forwards: any AIForwardDirectory
    public let sessions: any AISessionService
    public let transfers: any AITransferService
    public let approvals: any AIApprovalGate
    public let redactor: any AISecretRedactor

    public init(
        hosts: any AIHostDirectory,
        groups: any AIGroupDirectory,
        forwards: any AIForwardDirectory,
        sessions: any AISessionService,
        transfers: any AITransferService,
        approvals: any AIApprovalGate,
        redactor: any AISecretRedactor = AIPassThroughRedactor()
    ) {
        self.hosts = hosts
        self.groups = groups
        self.forwards = forwards
        self.sessions = sessions
        self.transfers = transfers
        self.approvals = approvals
        self.redactor = redactor
    }
}
