import Foundation
import SwiftData

@Model
public final class Host {
    @Attribute(.unique) public var id: UUID = UUID()
    public var label: String = ""
    public var hostname: String = ""
    public var port: Int = 22

    public var folder: Folder? = nil
    public var identity: Identity? = nil

    public var usernameOverride: String = ""

    public var jumpHost: Host? = nil
    @Relationship(deleteRule: .nullify, inverse: \Host.jumpHost)
    public var jumpDependents: [Host] = []

    public var symbol: String? = nil
    public var tintName: String? = nil
    @Attribute(originalName: "tint") public var legacyTint: Int? = nil
    public var paletteID: String? = nil
    @Attribute(originalName: "palette") public var legacyPalette: Int? = nil
    public var fontFamily: String? = nil
    public var fontSize: Double? = nil
    public var startupCommand: String = ""
    public var aiVisible: Bool = false
    public var aiConfirmationRaw: Int = HostCommandConfirmation.followDefault.rawValue
    public var aiTabRaw: Int = HostAITabVisibility.followDefault.rawValue
    public var isPinned: Bool = false
    public var pinOrder: Int = 0
    public var detectedOS: String = ""

    @Relationship(deleteRule: .cascade, inverse: \Forward.host)
    public var forwards: [Forward] = []

    @Relationship(deleteRule: .cascade, inverse: \NetworkRoute.host)
    public var networkRoutes: [NetworkRoute] = []

    public var sortIndex: Int = 0
    public var createdAt: Date = Date()
    public var lastConnectedAt: Date? = nil

    public init(
        id: UUID = UUID(),
        label: String = "",
        hostname: String = "",
        port: Int = 22,
        folder: Folder? = nil,
        identity: Identity? = nil,
        usernameOverride: String = "",
        jumpHost: Host? = nil,
        symbol: String? = nil,
        tint: TintName? = nil,
        paletteID: String? = nil,
        fontFamily: String? = nil,
        fontSize: Double? = nil,
        startupCommand: String = "",
        aiVisible: Bool = false,
        aiConfirmation: HostCommandConfirmation = .followDefault,
        aiTab: HostAITabVisibility = .followDefault,
        isPinned: Bool = false,
        pinOrder: Int = 0,
        detectedOS: String = "",
        sortIndex: Int = 0,
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.folder = folder
        self.identity = identity
        self.usernameOverride = usernameOverride
        self.jumpHost = jumpHost
        self.symbol = symbol
        self.tintName = tint?.rawValue
        self.paletteID = paletteID
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.startupCommand = startupCommand
        self.aiVisible = aiVisible
        self.aiConfirmationRaw = aiConfirmation.rawValue
        self.aiTabRaw = aiTab.rawValue
        self.isPinned = isPinned
        self.pinOrder = pinOrder
        self.detectedOS = detectedOS
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }

    public var tint: TintName? {
        get { tintName.flatMap(TintName.init(rawValue:)) }
        set { tintName = newValue?.rawValue }
    }

    public var aiConfirmation: HostCommandConfirmation {
        get { HostCommandConfirmation(rawValue: aiConfirmationRaw) ?? .followDefault }
        set { aiConfirmationRaw = newValue.rawValue }
    }

    public var aiTab: HostAITabVisibility {
        get { HostAITabVisibility(rawValue: aiTabRaw) ?? .followDefault }
        set { aiTabRaw = newValue.rawValue }
    }
}

public struct HostSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let label: String
    public let hostname: String
    public let port: Int
    public let folderID: UUID?
    public let folderName: String?
    public let identityID: UUID?
    public let identityName: String?
    public let usernameOverride: String
    public let jumpHostID: UUID?
    public let jumpHostLabel: String?
    public let symbol: String?
    public let tint: TintName?
    public let paletteID: String?
    public let fontFamily: String?
    public let fontSize: Double?
    public let startupCommand: String
    public let aiVisible: Bool
    public let aiConfirmation: HostCommandConfirmation
    public let aiTab: HostAITabVisibility
    public let isPinned: Bool
    public let pinOrder: Int
    public let detectedOS: String
    public let sortIndex: Int
    public let createdAt: Date
    public let lastConnectedAt: Date?

    public init(
        id: UUID,
        label: String,
        hostname: String,
        port: Int,
        folderID: UUID?,
        folderName: String?,
        identityID: UUID?,
        identityName: String?,
        usernameOverride: String,
        jumpHostID: UUID?,
        jumpHostLabel: String?,
        symbol: String? = nil,
        tint: TintName?,
        paletteID: String?,
        fontFamily: String?,
        fontSize: Double?,
        startupCommand: String,
        aiVisible: Bool,
        aiConfirmation: HostCommandConfirmation = .followDefault,
        aiTab: HostAITabVisibility = .followDefault,
        isPinned: Bool = false,
        pinOrder: Int = 0,
        detectedOS: String,
        sortIndex: Int,
        createdAt: Date,
        lastConnectedAt: Date?
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.folderID = folderID
        self.folderName = folderName
        self.identityID = identityID
        self.identityName = identityName
        self.usernameOverride = usernameOverride
        self.jumpHostID = jumpHostID
        self.jumpHostLabel = jumpHostLabel
        self.symbol = symbol
        self.tint = tint
        self.paletteID = paletteID
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.startupCommand = startupCommand
        self.aiVisible = aiVisible
        self.aiConfirmation = aiConfirmation
        self.aiTab = aiTab
        self.isPinned = isPinned
        self.pinOrder = pinOrder
        self.detectedOS = detectedOS
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }

    public init(_ host: Host) {
        self.init(
            id: host.id,
            label: host.label,
            hostname: host.hostname,
            port: host.port,
            folderID: host.folder?.id,
            folderName: host.folder?.name,
            identityID: host.identity?.id,
            identityName: host.identity?.name,
            usernameOverride: host.usernameOverride,
            jumpHostID: host.jumpHost?.id,
            jumpHostLabel: host.jumpHost?.label,
            symbol: host.symbol,
            tint: host.tint,
            paletteID: host.paletteID,
            fontFamily: host.fontFamily,
            fontSize: host.fontSize,
            startupCommand: host.startupCommand,
            aiVisible: host.aiVisible,
            aiConfirmation: host.aiConfirmation,
            aiTab: host.aiTab,
            isPinned: host.isPinned,
            pinOrder: host.pinOrder,
            detectedOS: host.detectedOS,
            sortIndex: host.sortIndex,
            createdAt: host.createdAt,
            lastConnectedAt: host.lastConnectedAt
        )
    }
}

public struct HostConnectionSecrets: Sendable, Equatable {
    public let host: HostSnapshot
    public let username: String
    public let password: String?
    public let privateKey: String?
    public let passphrase: String?

    public init(
        host: HostSnapshot,
        username: String,
        password: String?,
        privateKey: String?,
        passphrase: String?
    ) {
        self.host = host
        self.username = username
        self.password = password
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
}

extension HostConnectionSecrets: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "HostConnectionSecrets(username: \(username), password: \(password == nil ? "nil" : "<redacted>"), privateKey: \(privateKey == nil ? "nil" : "<redacted>"), passphrase: \(passphrase == nil ? "nil" : "<redacted>"))"
    }

    public var debugDescription: String { description }
}
