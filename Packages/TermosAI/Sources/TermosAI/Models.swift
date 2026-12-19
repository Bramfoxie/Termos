import Foundation

public enum AICommandPolicy: String, Sendable, Codable, Equatable, CaseIterable {
    case confirmEach
    case autoRun
}

/// The shell that runs an agent's commands on a host.
public enum AIRemoteShell: String, Sendable, Equatable, CaseIterable {
    /// The user's login shell on a Unix-like host: sh, bash, zsh, fish or another.
    case posix
    case cmd
    /// Windows PowerShell 5.1.
    case powershell
    /// PowerShell 7 or later.
    case pwsh
}

/// What kind of system a host runs, so the agent can write commands and paths for it.
public struct AIRemotePlatform: Sendable, Equatable {
    public enum Family: String, Sendable, Equatable {
        case posix
        case windows
    }

    public var family: Family
    /// Nil when the family is known only from the OS name and no connection has shown the shell.
    public var shell: AIRemoteShell?

    public init(family: Family, shell: AIRemoteShell? = nil) {
        self.family = family
        self.shell = shell
    }

    public static let posix = AIRemotePlatform(family: .posix, shell: .posix)

    public static func windows(_ shell: AIRemoteShell?) -> AIRemotePlatform {
        AIRemotePlatform(family: .windows, shell: shell)
    }
}

/// A host as the AI sees it. It carries no credential field of any kind.
/// How a host logs in. Agents never see or set a password or a key.
public enum AIAuthMethod: String, Sendable, Equatable, CaseIterable {
    case ask
    case password
    case key
    case agent

    /// The methods an agent may set: both need no secret.
    public static let settable: [AIAuthMethod] = [.ask, .agent]
}

public struct AIHost: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var label: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var authMethod: AIAuthMethod
    public var groupID: UUID?
    public var groupName: String?
    /// A section of the group, or nil.
    public var sectionID: UUID?
    public var sectionName: String?
    public var operatingSystem: String
    public var commandPolicy: AICommandPolicy
    /// Nil when neither a connection nor the OS name showed it.
    public var platform: AIRemotePlatform?

    public init(
        id: UUID = UUID(),
        label: String = "",
        hostname: String = "",
        port: Int = 22,
        username: String = "",
        authMethod: AIAuthMethod = .ask,
        groupID: UUID? = nil,
        groupName: String? = nil,
        sectionID: UUID? = nil,
        sectionName: String? = nil,
        operatingSystem: String = "",
        commandPolicy: AICommandPolicy = .confirmEach,
        platform: AIRemotePlatform? = nil
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.groupID = groupID
        self.groupName = groupName
        self.sectionID = sectionID
        self.sectionName = sectionName
        self.operatingSystem = operatingSystem
        self.commandPolicy = commandPolicy
        self.platform = platform
    }
}

public struct AINewHost: Sendable, Equatable {
    public var label: String
    public var hostname: String
    public var port: Int
    public var username: String
    /// `.ask` or `.agent`.
    public var authMethod: AIAuthMethod
    public var groupID: UUID?

    public init(
        label: String = "",
        hostname: String,
        port: Int = 22,
        username: String = "",
        authMethod: AIAuthMethod = .ask,
        groupID: UUID? = nil
    ) {
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.groupID = groupID
    }
}

public struct AICreatedHost: Sendable, Equatable {
    public var host: AIHost
    /// Whether the new host is visible to AI. The user decides in the app, so this is normally false.
    public var exposedToAI: Bool

    public init(host: AIHost, exposedToAI: Bool) {
        self.host = host
        self.exposedToAI = exposedToAI
    }
}

public enum AICreateHostOutcome: Sendable, Equatable {
    case created(AICreatedHost)
    case groupNotFound
}

public enum AIGroupChange: Sendable, Equatable {
    case unchanged
    case ungroup
    case group(UUID)
}

public enum AISectionChange: Sendable, Equatable {
    /// Keeps the section, or clears it when the host moves to another group.
    case unchanged
    case clear
    /// A section of the group the host is in after the edit.
    case section(UUID)
}

public struct AIHostEdit: Sendable, Equatable {
    public var label: String?
    public var hostname: String?
    public var port: Int?
    public var username: String?
    /// `.ask` or `.agent`; nil keeps the method.
    public var authMethod: AIAuthMethod?
    public var group: AIGroupChange
    public var section: AISectionChange
    public var operatingSystem: String?

    public init(
        label: String? = nil,
        hostname: String? = nil,
        port: Int? = nil,
        username: String? = nil,
        authMethod: AIAuthMethod? = nil,
        group: AIGroupChange = .unchanged,
        section: AISectionChange = .unchanged,
        operatingSystem: String? = nil
    ) {
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.group = group
        self.section = section
        self.operatingSystem = operatingSystem
    }

    /// Compare against the stored host in the same isolation step as the edit.
    public func changesEndpoint(of host: AIHost) -> Bool {
        if let hostname, !hostname.utf8.elementsEqual(host.hostname.utf8) { return true }
        if let port, port != host.port { return true }
        if let username, !username.utf8.elementsEqual(host.username.utf8) { return true }
        return false
    }
}

public enum AIHostEditOutcome: Sendable, Equatable {
    case updated(AIHost)
    case hostNotFound
    case groupNotFound
    /// The section is not one of the group the host would be in.
    case sectionNotFound
    /// The edit would change the method of a host that logs in with a saved password or key.
    case loginLocked
}

public struct AIGroupSection: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

public struct AIGroup: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var symbol: String
    /// Number of AI-visible hosts in the group.
    public var visibleHostCount: Int
    /// The sections of the group in order.
    public var sections: [AIGroupSection]

    public init(
        id: UUID = UUID(), name: String, symbol: String = "folder.fill", visibleHostCount: Int = 0,
        sections: [AIGroupSection] = []
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.visibleHostCount = visibleHostCount
        self.sections = sections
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

    public init?(wireValue: String) {
        guard let match = Self.allCases.first(where: { $0.wireValue == wireValue }) else { return nil }
        self = match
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

public enum AICreateForwardOutcome: Sendable, Equatable {
    case created(AIForward)
    case hostNotFound
}

public struct AISessionInfo: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var hostID: UUID
    public var hostLabel: String
    public var state: String
    /// The platform the session's connection reported. Nil until it is known.
    public var platform: AIRemotePlatform?
    public var operatingSystem: String?

    public init(
        id: UUID = UUID(), hostID: UUID, hostLabel: String = "", state: String = "connected",
        platform: AIRemotePlatform? = nil, operatingSystem: String? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.state = state
        self.platform = platform
        self.operatingSystem = operatingSystem
    }
}

/// What the package needs to know about a session at the moment it acts.
public struct AISessionAuthority: Sendable, Equatable {
    public var session: AISessionInfo
    public var policy: AICommandPolicy
    /// Changes whenever the host's AI visibility or command policy changes or the session is
    /// replaced. The package only compares it for equality.
    public var revision: UInt64
    /// True when the session's login has a saved password that a command may give to sudo.
    public var offersSudoPriming: Bool
    /// True when `.autoRun` also covers a command that gives the saved password to sudo.
    /// When false, such a command is approved one at a time under every policy.
    public var autoRunPrimesSudo: Bool
    /// True when `.autoRun` also covers an upload or download that reads or writes a file on this Mac.
    /// When false, such a transfer is approved one at a time under every policy.
    public var autoRunTransfersLocalFiles: Bool

    public init(
        session: AISessionInfo, policy: AICommandPolicy, revision: UInt64, offersSudoPriming: Bool = false,
        autoRunPrimesSudo: Bool = false, autoRunTransfersLocalFiles: Bool = false
    ) {
        self.session = session
        self.policy = policy
        self.revision = revision
        self.offersSudoPriming = offersSudoPriming
        self.autoRunPrimesSudo = autoRunPrimesSudo
        self.autoRunTransfersLocalFiles = autoRunTransfersLocalFiles
    }
}

public enum AIConnectOutcome: Sendable, Equatable {
    case connected(AISessionInfo)
    case hostNotFound
    case failed(AIServiceFailure)
}

public struct AIRunRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var command: String
    public var revision: UInt64
    /// Validates sudo with the saved password before the command. The command itself gets no input.
    public var primesSudo: Bool

    public init(sessionID: UUID, command: String, revision: UInt64, primesSudo: Bool = false) {
        self.sessionID = sessionID
        self.command = command
        self.revision = revision
        self.primesSudo = primesSudo
    }
}

public enum AIRunOutcome: Sendable, Equatable {
    case finished(exitCode: Int?)
    case notFound
    /// The authority revision no longer matches. Nothing was run.
    case stale
    case failed(AIServiceFailure)
}

public struct AIUploadRequest: Sendable, Equatable {
    /// Names this transfer in later calls to the service.
    public var id: UUID
    public var sessionID: UUID
    public var remotePath: String
    public var revision: UInt64
    public var byteCount: Int64?
    /// The resolved path on this Mac when the source is a local file, nil for inline content.
    public var localPath: String?

    public init(
        sessionID: UUID, remotePath: String, revision: UInt64, byteCount: Int64?, localPath: String? = nil,
        id: UUID = UUID()
    ) {
        self.id = id
        self.sessionID = sessionID
        self.remotePath = remotePath
        self.revision = revision
        self.byteCount = byteCount
        self.localPath = localPath
    }
}

public struct AIDownloadRequest: Sendable, Equatable {
    /// Names this transfer in later calls to the service.
    public var id: UUID
    public var sessionID: UUID
    public var remotePath: String
    public var revision: UInt64
    /// The resolved path on this Mac when the destination is a local file, nil for inline content.
    public var localPath: String?

    public init(sessionID: UUID, remotePath: String, revision: UInt64, localPath: String? = nil, id: UUID = UUID()) {
        self.id = id
        self.sessionID = sessionID
        self.remotePath = remotePath
        self.revision = revision
        self.localPath = localPath
    }
}

public enum AITransferOutcome: Sendable, Equatable {
    case completed(bytes: Int64)
    case notFound
    /// The authority revision no longer matches. Nothing was transferred.
    case stale
    /// Replacing an existing file was interrupted on a server without an atomic rename. Its
    /// previous version may now be at `backupPath`.
    case recoveryRequired(backupPath: String)
    case failed(AIServiceFailure)
}
