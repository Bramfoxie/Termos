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

public struct HostEdit: Sendable {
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
        let folder = try StoreSupport.folderChecked(in: context, id: input.folderID, kind: .hosts)
        let identity = try identityChecked(in: context, id: input.identityID)
        let jumpHost = try jumpHostChecked(in: context, id: input.jumpHostID, hostID: input.id, hosts: hosts)
        let host = Host(
            id: input.id,
            label: try StoreValidation.label(input.label),
            hostname: try StoreValidation.hostname(input.hostname),
            port: try StoreValidation.port(input.port),
            folder: folder,
            identity: identity,
            usernameOverride: try StoreValidation.username(input.usernameOverride),
            jumpHost: jumpHost,
            symbol: try StoreValidation.symbol(input.symbol),
            tint: input.tint,
            paletteID: try StoreValidation.paletteID(input.paletteID),
            fontFamily: try StoreValidation.fontFamily(input.fontFamily),
            fontSize: try StoreValidation.fontSize(input.fontSize),
            startupCommand: input.startupCommand,
            aiVisible: input.aiVisible,
            aiConfirmation: input.aiConfirmation,
            aiTab: input.aiTab,
            sortIndex: StoreSupport.nextSortIndex(hosts.map(\.sortIndex))
        )
        context.insert(host)
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func update(_ id: UUID, _ edit: HostEdit) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        let hosts = try context.fetch(FetchDescriptor<Host>())
        let folder = try StoreSupport.folderChecked(in: context, id: edit.folderID, kind: .hosts)
        let identity = try identityChecked(in: context, id: edit.identityID)
        let jumpHost = try jumpHostChecked(in: context, id: edit.jumpHostID, hostID: id, hosts: hosts)
        host.label = try StoreValidation.label(edit.label)
        host.hostname = try StoreValidation.hostname(edit.hostname)
        host.port = try StoreValidation.port(edit.port)
        host.folder = folder
        host.identity = identity
        host.usernameOverride = try StoreValidation.username(edit.usernameOverride)
        host.jumpHost = jumpHost
        host.symbol = try StoreValidation.symbol(edit.symbol)
        host.tint = edit.tint
        host.paletteID = try StoreValidation.paletteID(edit.paletteID)
        host.fontFamily = try StoreValidation.fontFamily(edit.fontFamily)
        host.fontSize = try StoreValidation.fontSize(edit.fontSize)
        host.startupCommand = edit.startupCommand
        host.aiVisible = edit.aiVisible
        host.aiConfirmation = edit.aiConfirmation
        host.aiTab = edit.aiTab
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
    private func identityChecked(in context: ModelContext, id: UUID?) throws -> Identity? {
        guard let id else { return nil }
        let identities = try context.fetch(FetchDescriptor<Identity>())
        guard let identity = identities.first(where: { $0.id == id }) else {
            throw StoreError.unknownIdentity
        }
        return identity
    }

    @StoreActor
    private func jumpHostChecked(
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
}
