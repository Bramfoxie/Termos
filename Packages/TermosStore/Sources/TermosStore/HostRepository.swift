import Foundation
import SwiftData

public struct NewHost: Sendable {
    public var id: UUID
    public var label: String
    public var hostname: String
    public var port: Int
    public var folderID: UUID?
    public var identityID: UUID?
    public var usernameOverride: String
    public var jumpHostID: UUID?
    public var symbol: String?
    public var tint: TintName?
    public var paletteID: String?
    public var fontFamily: String?
    public var fontSize: Double?
    public var startupCommand: String
    public var aiVisible: Bool
    public var aiConfirmation: HostCommandConfirmation
    public var aiTab: HostAITabVisibility

    public init(
        id: UUID = UUID(),
        label: String,
        hostname: String,
        port: Int = StoreValidation.defaultSSHPort,
        folderID: UUID? = nil,
        identityID: UUID? = nil,
        usernameOverride: String = "",
        jumpHostID: UUID? = nil,
        symbol: String? = nil,
        tint: TintName? = nil,
        paletteID: String? = nil,
        fontFamily: String? = nil,
        fontSize: Double? = nil,
        startupCommand: String = "",
        aiVisible: Bool = false,
        aiConfirmation: HostCommandConfirmation = .followDefault,
        aiTab: HostAITabVisibility = .followDefault
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.folderID = folderID
        self.identityID = identityID
        self.usernameOverride = usernameOverride
        self.jumpHostID = jumpHostID
        self.symbol = symbol
        self.tint = tint
        self.paletteID = paletteID
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.startupCommand = startupCommand
        self.aiVisible = aiVisible
        self.aiConfirmation = aiConfirmation
        self.aiTab = aiTab
    }
}

public struct HostEdit: Sendable, Equatable {
    public var label: String
    public var hostname: String
    public var port: Int
    public var folderID: UUID?
    public var identityID: UUID?
    public var usernameOverride: String
    public var jumpHostID: UUID?
    public var symbol: String?
    public var tint: TintName?
    public var paletteID: String?
    public var fontFamily: String?
    public var fontSize: Double?
    public var startupCommand: String
    public var aiVisible: Bool
    public var aiConfirmation: HostCommandConfirmation
    public var aiTab: HostAITabVisibility

    public init(
        label: String,
        hostname: String,
        port: Int = StoreValidation.defaultSSHPort,
        folderID: UUID? = nil,
        identityID: UUID? = nil,
        usernameOverride: String = "",
        jumpHostID: UUID? = nil,
        symbol: String? = nil,
        tint: TintName? = nil,
        paletteID: String? = nil,
        fontFamily: String? = nil,
        fontSize: Double? = nil,
        startupCommand: String = "",
        aiVisible: Bool = false,
        aiConfirmation: HostCommandConfirmation = .followDefault,
        aiTab: HostAITabVisibility = .followDefault
    ) {
        self.label = label
        self.hostname = hostname
        self.port = port
        self.folderID = folderID
        self.identityID = identityID
        self.usernameOverride = usernameOverride
        self.jumpHostID = jumpHostID
        self.symbol = symbol
        self.tint = tint
        self.paletteID = paletteID
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.startupCommand = startupCommand
        self.aiVisible = aiVisible
        self.aiConfirmation = aiConfirmation
        self.aiTab = aiTab
    }

    /// An edit that writes `host` back unchanged; callers then change single fields.
    public init(_ host: HostSnapshot) {
        self.init(
            label: host.label,
            hostname: host.hostname,
            port: host.port,
            folderID: host.folderID,
            identityID: host.identityID,
            usernameOverride: host.usernameOverride,
            jumpHostID: host.jumpHostID,
            symbol: host.symbol,
            tint: host.tint,
            paletteID: host.paletteID,
            fontFamily: host.fontFamily,
            fontSize: host.fontSize,
            startupCommand: host.startupCommand,
            aiVisible: host.aiVisible,
            aiConfirmation: host.aiConfirmation,
            aiTab: host.aiTab
        )
    }

    /// Takes every field that differs between `original` and `draft`, and keeps the rest.
    public mutating func apply(_ draft: HostEdit, changedSince original: HostEdit) {
        take(\.label, of: draft, changedSince: original)
        take(\.hostname, of: draft, changedSince: original)
        take(\.port, of: draft, changedSince: original)
        take(\.folderID, of: draft, changedSince: original)
        take(\.identityID, of: draft, changedSince: original)
        take(\.usernameOverride, of: draft, changedSince: original)
        take(\.jumpHostID, of: draft, changedSince: original)
        take(\.symbol, of: draft, changedSince: original)
        take(\.tint, of: draft, changedSince: original)
        take(\.paletteID, of: draft, changedSince: original)
        take(\.fontFamily, of: draft, changedSince: original)
        take(\.fontSize, of: draft, changedSince: original)
        take(\.startupCommand, of: draft, changedSince: original)
        take(\.aiVisible, of: draft, changedSince: original)
        take(\.aiConfirmation, of: draft, changedSince: original)
        take(\.aiTab, of: draft, changedSince: original)
    }

    private mutating func take<Value: Equatable>(
        _ field: WritableKeyPath<HostEdit, Value>, of draft: HostEdit, changedSince original: HostEdit
    ) {
        if draft[keyPath: field] != original[keyPath: field] { self[keyPath: field] = draft[keyPath: field] }
    }
}

extension NewHost {
    public init(id: UUID = UUID(), _ edit: HostEdit) {
        self.init(
            id: id,
            label: edit.label,
            hostname: edit.hostname,
            port: edit.port,
            folderID: edit.folderID,
            identityID: edit.identityID,
            usernameOverride: edit.usernameOverride,
            jumpHostID: edit.jumpHostID,
            symbol: edit.symbol,
            tint: edit.tint,
            paletteID: edit.paletteID,
            fontFamily: edit.fontFamily,
            fontSize: edit.fontSize,
            startupCommand: edit.startupCommand,
            aiVisible: edit.aiVisible,
            aiConfirmation: edit.aiConfirmation,
            aiTab: edit.aiTab
        )
    }
}

public protocol HostRepository: Sendable {
    @StoreActor func list(folderID: UUID?) throws -> [HostSnapshot]
    @StoreActor func get(_ id: UUID) throws -> HostSnapshot
    @StoreActor func create(_ input: NewHost) throws -> HostSnapshot
    @StoreActor func update(_ id: UUID, _ edit: HostEdit) throws -> HostSnapshot
    @StoreActor func delete(_ id: UUID) throws
    @StoreActor func reorder(_ ids: [UUID]) throws -> [HostSnapshot]
    @StoreActor func markConnected(_ id: UUID) throws -> HostSnapshot
    /// Sets the last connection time to `date`, which may be any past moment.
    @StoreActor func setLastConnectedAt(_ date: Date, for id: UUID) throws -> HostSnapshot
    /// Pins a host after the hosts already pinned, or unpins it.
    @StoreActor func setPinned(_ pinned: Bool, for id: UUID) throws -> HostSnapshot
    /// Orders the pinned hosts. `ids` must be exactly the pinned hosts.
    @StoreActor func reorderPinned(_ ids: [UUID]) throws -> [HostSnapshot]
    @StoreActor func recordDetectedOS(_ os: String, for id: UUID) throws -> HostSnapshot
    @StoreActor func connectionSecrets(for id: UUID) throws -> HostConnectionSecrets
}

public struct LiveHostRepository: HostRepository {
    private let container: ModelContainer
    private let secrets: any SecretStore

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.container = container
        self.secrets = secretStore
    }

    public func list(folderID: UUID?) throws -> [HostSnapshot] {
        let context = ModelContext(container)
        let hosts = try context.fetch(FetchDescriptor<Host>())
        return hosts
            .filter { folderID == nil || $0.folder?.id == folderID }
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(HostSnapshot.init)
    }

    public func get(_ id: UUID) throws -> HostSnapshot {
        let context = ModelContext(container)
        return HostSnapshot(try StoreSupport.host(in: context, id: id))
    }

    public func create(_ input: NewHost) throws -> HostSnapshot {
        let context = ModelContext(container)
        let hosts = try context.fetch(FetchDescriptor<Host>())
        guard !hosts.contains(where: { $0.id == input.id }) else { throw StoreError.saveFailed }
        let fields = try Fields(
            hostID: input.id, label: input.label, hostname: input.hostname, port: input.port,
            folderID: input.folderID, identityID: input.identityID,
            usernameOverride: input.usernameOverride, jumpHostID: input.jumpHostID,
            symbol: input.symbol, tint: input.tint, paletteID: input.paletteID,
            fontFamily: input.fontFamily, fontSize: input.fontSize,
            startupCommand: input.startupCommand, aiVisible: input.aiVisible,
            aiConfirmation: input.aiConfirmation, aiTab: input.aiTab,
            context: context, hosts: hosts)
        let host = Host(id: input.id, sortIndex: StoreSupport.nextSortIndex(hosts.map(\.sortIndex)))
        fields.apply(to: host)
        context.insert(host)
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func update(_ id: UUID, _ edit: HostEdit) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        let hosts = try context.fetch(FetchDescriptor<Host>())
        let fields = try Fields(
            hostID: id, label: edit.label, hostname: edit.hostname, port: edit.port,
            folderID: edit.folderID, identityID: edit.identityID,
            usernameOverride: edit.usernameOverride, jumpHostID: edit.jumpHostID,
            symbol: edit.symbol, tint: edit.tint, paletteID: edit.paletteID,
            fontFamily: edit.fontFamily, fontSize: edit.fontSize,
            startupCommand: edit.startupCommand, aiVisible: edit.aiVisible,
            aiConfirmation: edit.aiConfirmation, aiTab: edit.aiTab,
            context: context, hosts: hosts)
        fields.apply(to: host)
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        context.delete(host)
        try StoreSupport.save(context)
    }

    public func reorder(_ ids: [UUID]) throws -> [HostSnapshot] {
        let context = ModelContext(container)
        let hosts = try context.fetch(FetchDescriptor<Host>())
        try StoreSupport.reorder(hosts, ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return try list(folderID: nil)
    }

    public func markConnected(_ id: UUID) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        host.lastConnectedAt = Date()
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func setLastConnectedAt(_ date: Date, for id: UUID) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        host.lastConnectedAt = date
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func setPinned(_ pinned: Bool, for id: UUID) throws -> HostSnapshot {
        let context = ModelContext(container)
        let hosts = try context.fetch(FetchDescriptor<Host>())
        guard let host = hosts.first(where: { $0.id == id }) else { throw StoreError.recordNotFound }
        guard host.isPinned != pinned else { return HostSnapshot(host) }
        host.pinOrder = pinned ? StoreSupport.nextSortIndex(hosts.filter(\.isPinned).map(\.pinOrder)) : 0
        host.isPinned = pinned
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func reorderPinned(_ ids: [UUID]) throws -> [HostSnapshot] {
        let context = ModelContext(container)
        let pinned = try context.fetch(FetchDescriptor<Host>()).filter(\.isPinned)
        try StoreSupport.reorder(pinned, ids: ids, idOf: \.id, setIndex: { $0.pinOrder = $1 })
        try StoreSupport.save(context)
        return try list(folderID: nil)
    }

    public func recordDetectedOS(_ os: String, for id: UUID) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        host.detectedOS = os
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func connectionSecrets(for id: UUID) throws -> HostConnectionSecrets {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        let username: String
        if !host.usernameOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            username = host.usernameOverride
        } else {
            username = host.identity?.username ?? ""
        }
        guard let identity = host.identity else {
            return HostConnectionSecrets(
                host: HostSnapshot(host),
                username: username,
                password: nil,
                privateKey: nil,
                passphrase: nil
            )
        }
        let credentials = try StoreSupport.credentials(for: identity, store: secrets)
        return HostConnectionSecrets(
            host: HostSnapshot(host),
            username: username,
            password: credentials.password,
            privateKey: credentials.privateKey,
            passphrase: credentials.passphrase
        )
    }

    @StoreActor
    private static func identityChecked(in context: ModelContext, id: UUID?) throws -> Identity? {
        guard let id else { return nil }
        let identities = try context.fetch(FetchDescriptor<Identity>())
        guard let identity = identities.first(where: { $0.id == id }) else {
            throw StoreError.unknownIdentity
        }
        return identity
    }

    @StoreActor
    private static func jumpHostChecked(
        in context: ModelContext,
        id: UUID?,
        hostID: UUID,
        hosts: [Host]
    ) throws -> Host? {
        guard let id else { return nil }
        if id != hostID {
            guard hosts.contains(where: { $0.id == id }) else { throw StoreError.unknownHost }
        }
        let links = hosts.map { (id: $0.id, jumpHostID: $0.jumpHost?.id) }
        _ = try StoreValidation.jumpHost(hostID: hostID, jumpHostID: id, links: links)
        let all = try context.fetch(FetchDescriptor<Host>())
        return all.first(where: { $0.id == id })
    }

    /// Validated fields shared by create and update.
    private struct Fields {
        let label: String
        let hostname: String
        let port: Int
        let folder: Folder?
        let identity: Identity?
        let usernameOverride: String
        let jumpHost: Host?
        let symbol: String?
        let tint: TintName?
        let paletteID: String?
        let fontFamily: String?
        let fontSize: Double?
        let startupCommand: String
        let aiVisible: Bool
        let aiConfirmation: HostCommandConfirmation
        let aiTab: HostAITabVisibility

        @StoreActor
        init(
            hostID: UUID,
            label: String,
            hostname: String,
            port: Int,
            folderID: UUID?,
            identityID: UUID?,
            usernameOverride: String,
            jumpHostID: UUID?,
            symbol: String?,
            tint: TintName?,
            paletteID: String?,
            fontFamily: String?,
            fontSize: Double?,
            startupCommand: String,
            aiVisible: Bool,
            aiConfirmation: HostCommandConfirmation,
            aiTab: HostAITabVisibility,
            context: ModelContext,
            hosts: [Host]
        ) throws {
            self.folder = try StoreSupport.folderChecked(in: context, id: folderID, kind: .hosts)
            self.identity = try LiveHostRepository.identityChecked(in: context, id: identityID)
            self.jumpHost = try LiveHostRepository.jumpHostChecked(
                in: context, id: jumpHostID, hostID: hostID, hosts: hosts)
            self.label = try StoreValidation.label(label)
            self.hostname = try StoreValidation.hostname(hostname)
            self.port = try StoreValidation.port(port)
            self.usernameOverride = try StoreValidation.username(usernameOverride)
            self.symbol = try StoreValidation.symbol(symbol)
            self.tint = tint
            self.paletteID = try StoreValidation.paletteID(paletteID)
            self.fontFamily = try StoreValidation.fontFamily(fontFamily)
            self.fontSize = try StoreValidation.fontSize(fontSize)
            self.startupCommand = startupCommand
            self.aiVisible = aiVisible
            self.aiConfirmation = aiConfirmation
            self.aiTab = aiTab
        }

        func apply(to host: Host) {
            host.label = label
            host.hostname = hostname
            host.port = port
            host.folder = folder
            host.identity = identity
            host.usernameOverride = usernameOverride
            host.jumpHost = jumpHost
            host.symbol = symbol
            host.tint = tint
            host.paletteID = paletteID
            host.fontFamily = fontFamily
            host.fontSize = fontSize
            host.startupCommand = startupCommand
            host.aiVisible = aiVisible
            host.aiConfirmation = aiConfirmation
            host.aiTab = aiTab
        }
    }
}
