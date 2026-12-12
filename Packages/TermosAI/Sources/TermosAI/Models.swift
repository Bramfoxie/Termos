import Foundation

public enum AICommandPolicy: String, Sendable, Codable, Equatable, CaseIterable {
    case confirmEach
    case autoRun
}

public struct AIHost: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var label: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var groupID: UUID?
    public var groupName: String?
    public var operatingSystem: String
    public var commandPolicy: AICommandPolicy
    public var exposedToAI: Bool

    public init(
        id: UUID = UUID(),
        label: String = "",
        hostname: String = "",
        port: Int = 22,
        username: String = "",
        groupID: UUID? = nil,
        groupName: String? = nil,
        operatingSystem: String = "",
        commandPolicy: AICommandPolicy = .confirmEach,
        exposedToAI: Bool = false
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.groupID = groupID
        self.groupName = groupName
        self.operatingSystem = operatingSystem
        self.commandPolicy = commandPolicy
        self.exposedToAI = exposedToAI
    }
}

public struct AINewHost: Sendable, Equatable {
    public var label: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var groupID: UUID?

    public init(
        label: String = "",
        hostname: String,
        port: Int = 22,
        username: String = "",
        groupID: UUID? = nil
    ) {
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.groupID = groupID
    }
}

public struct AIHostEdit: Sendable, Equatable {
    public var label: String?
    public var hostname: String?
    public var port: Int?
    public var username: String?
    public var groupID: UUID??
    public var operatingSystem: String?

    public init(
        label: String? = nil,
        hostname: String? = nil,
        port: Int? = nil,
        username: String? = nil,
        groupID: UUID?? = nil,
        operatingSystem: String? = nil
    ) {
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.groupID = groupID
        self.operatingSystem = operatingSystem
    }
}

public struct AIGroup: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var symbol: String

    public init(id: UUID = UUID(), name: String, symbol: String = "folder.fill") {
        self.id = id
        self.name = name
        self.symbol = symbol
    }
}

public struct AINewGroup: Sendable, Equatable {
    public var name: String
    public var symbol: String

    public init(name: String, symbol: String = "folder.fill") {
        self.name = name
        self.symbol = symbol
    }
}

public enum AIForwardDirection: String, Sendable, Codable, Equatable, CaseIterable {
    case localToRemote
    case remoteToLocal

    public var wireValue: String {
        switch self {
        case .localToRemote: return "local_to_remote"
        case .remoteToLocal: return "remote_to_local"
        }
    }

    public var defaultDestHost: String {
        switch self {
        case .localToRemote: return "localhost"
        case .remoteToLocal: return "127.0.0.1"
        }
    }

    public static func parse(_ text: String) -> AIForwardDirection? {
        switch text.lowercased() {
        case "local_to_remote", "local", "l": return .localToRemote
        case "remote_to_local", "remote", "r": return .remoteToLocal
        default: return nil
        }
    }
}

public struct AIForwardRule: Sendable, Equatable {
    public var listenPort: Int
    public var destHost: String
    public var destPort: Int

    public init(listenPort: Int, destHost: String, destPort: Int) {
        self.listenPort = listenPort
        self.destHost = destHost
        self.destPort = destPort
    }
}

public struct AINewForward: Sendable, Equatable {
    public var name: String
    public var direction: AIForwardDirection
    public var hostID: UUID
    public var rules: [AIForwardRule]

    public init(name: String = "", direction: AIForwardDirection, hostID: UUID, rules: [AIForwardRule]) {
        self.name = name
        self.direction = direction
        self.hostID = hostID
        self.rules = rules
    }
}

public struct AIForward: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var direction: AIForwardDirection
    public var hostID: UUID
    public var enabled: Bool
    public var status: String
    public var rules: [AIForwardRule]

    public init(
        id: UUID = UUID(),
        name: String = "",
        direction: AIForwardDirection = .localToRemote,
        hostID: UUID,
        enabled: Bool = false,
        status: String = "inactive",
        rules: [AIForwardRule] = []
    ) {
        self.id = id
        self.name = name
        self.direction = direction
        self.hostID = hostID
        self.enabled = enabled
        self.status = status
        self.rules = rules
    }
}

public struct AISessionInfo: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var hostID: UUID
    public var hostLabel: String
    public var state: String

    public init(id: UUID = UUID(), hostID: UUID, hostLabel: String = "", state: String = "connected") {
        self.id = id
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.state = state
    }
}

public struct AICommandOutput: Sendable, Equatable {
    public var output: String
    public var exitCode: Int?
    public var isError: Bool

    public init(output: String, exitCode: Int? = nil, isError: Bool = false) {
        self.output = output
        self.exitCode = exitCode
        self.isError = isError
    }
}

public enum AIApprovalKind: Sendable, Equatable {
    case command(sessionID: UUID, command: String)
    case transfer(sessionID: UUID, detail: String, localPath: String?)
}

public struct AIApprovalRequest: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var hostLabel: String
    public var kind: AIApprovalKind

    public init(id: UUID = UUID(), hostLabel: String, kind: AIApprovalKind) {
        self.id = id
        self.hostLabel = hostLabel
        self.kind = kind
    }

    public var descriptor: String {
        switch kind {
        case .command(_, let command): return command
        case .transfer(_, let detail, _): return detail
        }
    }

    public var sessionID: UUID {
        switch kind {
        case .command(let id, _): return id
        case .transfer(let id, _, _): return id
        }
    }
}

public enum AIApprovalDecision: Sendable, Equatable {
    case allowOnce
    case allowSession
    case reject
}
