import Foundation
import SwiftData

public enum ForwardKind: Int, Codable, Sendable, CaseIterable {
    case local = 0
    case remote = 1
    case dynamic = 2
}

public enum AutoStartPolicy: Int, Codable, Sendable, CaseIterable {
    case followGlobal = 0
    case always = 1
    case never = 2
}

public struct ForwardRule: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var bindAddress: String
    public var listenPort: Int
    public var destinationHost: String?
    public var destinationPort: Int?

    public init(
        id: UUID = UUID(),
        bindAddress: String = "127.0.0.1",
        listenPort: Int = 8080,
        destinationHost: String? = nil,
        destinationPort: Int? = nil
    ) {
        self.id = id
        self.bindAddress = bindAddress
        self.listenPort = listenPort
        self.destinationHost = destinationHost
        self.destinationPort = destinationPort
    }
}

struct RulesPayload: Codable, Sendable {
    var version: Int
    var rules: [ForwardRule]
}

@Model
public final class Forward {
    @Attribute(.unique) public var id: UUID = UUID()
    public var name: String = ""
    public var kindRaw: Int = ForwardKind.local.rawValue
    public var rulesData: Data = Data()

    public var host: Host
    public var folder: Folder? = nil

    public var enabled: Bool = false
    public var autoStartRaw: Int = AutoStartPolicy.followGlobal.rawValue
    public var tintName: String? = nil
    @Attribute(originalName: "tint") public var legacyTint: Int? = nil
    public var sortIndex: Int = 0
    public var createdAt: Date = Date()
    public var lastConnectedAt: Date? = nil

    public init(
        id: UUID = UUID(),
        name: String = "",
        kind: ForwardKind = .local,
        host: Host,
        folder: Folder? = nil,
        enabled: Bool = false,
        autoStart: AutoStartPolicy = .followGlobal,
        tint: TintName? = nil,
        sortIndex: Int = 0,
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kindRaw = kind.rawValue
        self.host = host
        self.folder = folder
        self.enabled = enabled
        self.autoStartRaw = autoStart.rawValue
        self.tintName = tint?.rawValue
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }

    public var tint: TintName? {
        get { tintName.flatMap(TintName.init(rawValue:)) }
        set { tintName = newValue?.rawValue }
    }

    public var kind: ForwardKind {
        get { ForwardKind(rawValue: kindRaw) ?? .local }
        set { kindRaw = newValue.rawValue }
    }

    public var autoStart: AutoStartPolicy {
        get { AutoStartPolicy(rawValue: autoStartRaw) ?? .followGlobal }
        set { autoStartRaw = newValue.rawValue }
    }

    public static let rulesVersion = 1

    public static func encodeRules(_ rules: [ForwardRule]) -> Data? {
        try? JSONEncoder().encode(RulesPayload(version: rulesVersion, rules: rules))
    }

    public static func decodeRules(_ data: Data) -> [ForwardRule]? {
        if data.isEmpty { return [] }
        guard let payload = try? JSONDecoder().decode(RulesPayload.self, from: data),
              (1...rulesVersion).contains(payload.version) else {
            return nil
        }
        return payload.rules
    }

    public var decodedRules: [ForwardRule]? {
        get { Self.decodeRules(rulesData) }
        set {
            guard let rules = newValue, let data = Self.encodeRules(rules) else { return }
            rulesData = data
        }
    }
}

public struct ForwardSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let kind: ForwardKind
    public let rules: [ForwardRule]
    public let rulesCorrupt: Bool
    public let hostID: UUID
    public let hostLabel: String
    public let folderID: UUID?
    public let folderName: String?
    public let enabled: Bool
    public let autoStart: AutoStartPolicy
    public let tint: TintName?
    public let sortIndex: Int
    public let createdAt: Date
    public let lastConnectedAt: Date?

    public init(
        id: UUID,
        name: String,
        kind: ForwardKind,
        rules: [ForwardRule],
        rulesCorrupt: Bool = false,
        hostID: UUID,
        hostLabel: String,
        folderID: UUID?,
        folderName: String?,
        enabled: Bool,
        autoStart: AutoStartPolicy,
        tint: TintName?,
        sortIndex: Int,
        createdAt: Date,
        lastConnectedAt: Date?
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.rules = rules
        self.rulesCorrupt = rulesCorrupt
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.folderID = folderID
        self.folderName = folderName
        self.enabled = enabled
        self.autoStart = autoStart
        self.tint = tint
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }
}
