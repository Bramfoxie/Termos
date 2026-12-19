import Foundation
import SwiftData

/// How a host logs in.
public enum HostAuthMethod: Int, Codable, Sendable, CaseIterable {
    /// Nothing is saved: keys of the SSH agent are offered when an agent runs, then the user is
    /// asked for a password.
    case ask = 0
    /// The host's own password from the Keychain; the user is asked when none is saved.
    case password = 1
    /// A shared key.
    case key = 2
    /// The keys of the SSH agent.
    case agent = 3
}

@Model
public final class Host {
    @Attribute(.unique) public var id: UUID = UUID()
    public var label: String = ""
    public var hostname: String = ""
    public var port: Int = 22

    public var folder: Folder? = nil
    /// One of the sections of `folder`, or nil.
    public var section: FolderSection? = nil
    /// The shared key of a host that logs in with a key. Until `CredentialMigration` has handled
    /// the host it may also be a password or agent identity of schema version 3.
    public var identity: Identity? = nil

    /// The login user. Until the host is migrated it overrides the user of its identity.
    @Attribute(originalName: "usernameOverride") public var username: String = ""
    /// Nil until `CredentialMigration` has moved the host's login from its identity.
    public var authMethodRaw: Int? = nil
    /// The Keychain item of the host's own password.
    public var passwordRef: UUID? = nil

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
        username: String = "",
        authMethod: HostAuthMethod? = .ask,
        passwordRef: UUID? = nil,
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
        self.username = username
        self.authMethodRaw = authMethod?.rawValue
        self.passwordRef = passwordRef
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

    var isCredentialMigrated: Bool { authMethodRaw != nil }

    /// The stored method, or for a host not yet migrated the one its identity implies.
    public var authMethod: HostAuthMethod {
        if let authMethodRaw { return HostAuthMethod(rawValue: authMethodRaw) ?? .ask }
        switch identity?.kind {
        case .password: return .password
        case .key: return .key
        case .agent: return .agent
        case nil: return .ask
        }
    }

    /// The login user, for a host not yet migrated taken from its identity unless overridden.
    public var effectiveUsername: String {
        if isCredentialMigrated { return username }
        let override = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return override.isEmpty ? (identity?.username ?? "") : username
    }

    /// The shared key the host logs in with.
    public var key: Identity? {
        authMethod == .key ? identity : nil
    }

    /// The Keychain item of the host's password, for a host not yet migrated its identity's.
    var effectivePasswordRef: UUID? {
        if isCredentialMigrated { return authMethod == .password ? passwordRef : nil }
        guard identity?.kind == .password, case .password(let ref) = identity?.secret else { return nil }
        return ref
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
    /// One of the sections of the folder; nil for no section.
    public let sectionID: UUID?
    public let sectionTitle: String?
    public let username: String
    public let authMethod: HostAuthMethod
    /// The shared key of a host with method `.key`.
    public let keyID: UUID?
    public let keyName: String?
    /// True when the host has a saved password of its own.
    public let hasPassword: Bool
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
        sectionID: UUID? = nil,
        sectionTitle: String? = nil,
        username: String = "",
        authMethod: HostAuthMethod = .ask,
        keyID: UUID? = nil,
        keyName: String? = nil,
        hasPassword: Bool = false,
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
        self.sectionID = sectionID
        self.sectionTitle = sectionTitle
        self.username = username
        self.authMethod = authMethod
        self.keyID = keyID
        self.keyName = keyName
        self.hasPassword = hasPassword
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
            sectionID: host.section?.id,
            sectionTitle: host.section?.title,
            username: host.effectiveUsername,
            authMethod: host.authMethod,
            keyID: host.key?.id,
            keyName: host.key?.name,
            hasPassword: host.effectivePasswordRef != nil,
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
    /// The login user of `host`.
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
