import Foundation
import SwiftData

public struct NewForward: Sendable {
    public var id: UUID
    public var name: String
    public var hostID: UUID
    public var folderID: UUID?
    public var kind: ForwardKind
    public var rules: [ForwardRule]
    public var enabled: Bool
    public var autoStart: AutoStartPolicy
    public var tint: Int?

    public init(
        id: UUID = UUID(),
        name: String,
        hostID: UUID,
        folderID: UUID? = nil,
        kind: ForwardKind,
        rules: [ForwardRule],
        enabled: Bool = false,
        autoStart: AutoStartPolicy = .followGlobal,
        tint: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.hostID = hostID
        self.folderID = folderID
        self.kind = kind
        self.rules = rules
        self.enabled = enabled
        self.autoStart = autoStart
        self.tint = tint
    }
}

public struct ForwardEdit: Sendable {
    public var name: String
    public var hostID: UUID
    public var folderID: UUID?
    public var kind: ForwardKind
    public var rules: [ForwardRule]
    public var enabled: Bool
    public var autoStart: AutoStartPolicy
    public var tint: Int?

    public init(
        name: String,
        hostID: UUID,
        folderID: UUID? = nil,
        kind: ForwardKind,
        rules: [ForwardRule],
        enabled: Bool = false,
        autoStart: AutoStartPolicy = .followGlobal,
        tint: Int? = nil
    ) {
        self.name = name
        self.hostID = hostID
        self.folderID = folderID
        self.kind = kind
        self.rules = rules
        self.enabled = enabled
        self.autoStart = autoStart
        self.tint = tint
    }
}

public protocol ForwardRepository: Sendable {
    @StoreActor func list(folderID: UUID?) throws -> [ForwardSnapshot]
    @StoreActor func get(_ id: UUID) throws -> ForwardSnapshot
    @StoreActor func create(_ input: NewForward) throws -> ForwardSnapshot
    @StoreActor func update(_ id: UUID, _ edit: ForwardEdit) throws -> ForwardSnapshot
    @StoreActor func delete(_ id: UUID) throws
    @StoreActor func reorder(_ ids: [UUID]) throws -> [ForwardSnapshot]
    @StoreActor func setEnabled(_ enabled: Bool, for id: UUID) throws -> ForwardSnapshot
    @StoreActor func markConnected(_ id: UUID) throws -> ForwardSnapshot
}

public struct LiveForwardRepository: ForwardRepository {
    private let container: ModelContainer
    private let secrets: any SecretStore

    public init(container: ModelContainer, secretStore: any SecretStore) {
        self.container = container
        self.secrets = secretStore
    }

    public func list(folderID: UUID?) throws -> [ForwardSnapshot] {
        let context = ModelContext(container)
        let forwards = try context.fetch(FetchDescriptor<Forward>())
        return try forwards
            .filter { folderID == nil || $0.folder?.id == folderID }
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(snapshot)
    }

    public func get(_ id: UUID) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        return try snapshot(StoreSupport.forward(in: context, id: id))
    }

    public func create(_ input: NewForward) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let name = try StoreValidation.label(input.name)
        let rules = try StoreValidation.rules(input.rules, kind: input.kind)
        let host = try hostChecked(in: context, id: input.hostID)
        let folder = try StoreSupport.folderChecked(in: context, id: input.folderID, kind: .forwards)
        let forwards = try context.fetch(FetchDescriptor<Forward>())
        guard !forwards.contains(where: { $0.id == input.id }) else { throw StoreError.saveFailed }
        guard let rulesData = Forward.encodeRules(rules) else { throw StoreError.saveFailed }
        let forward = Forward(
            id: input.id,
            name: name,
            kind: input.kind,
            host: host,
            folder: folder,
            enabled: input.enabled,
            autoStart: input.autoStart,
            tint: try StoreValidation.tint(input.tint),
            sortIndex: StoreSupport.nextSortIndex(forwards.map(\.sortIndex))
        )
        forward.rulesData = rulesData
        context.insert(forward)
        try StoreSupport.save(context)
        return try snapshot(forward)
    }

    public func update(_ id: UUID, _ edit: ForwardEdit) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let forward = try StoreSupport.forward(in: context, id: id)
        let name = try StoreValidation.label(edit.name)
        let rules = try StoreValidation.rules(edit.rules, kind: edit.kind)
        let host = try hostChecked(in: context, id: edit.hostID)
        let folder = try StoreSupport.folderChecked(in: context, id: edit.folderID, kind: .forwards)
        guard let rulesData = Forward.encodeRules(rules) else { throw StoreError.saveFailed }
        forward.name = name
        forward.kind = edit.kind
        forward.rulesData = rulesData
        forward.host = host
        forward.folder = folder
        forward.enabled = edit.enabled
        forward.autoStart = edit.autoStart
        forward.tint = try StoreValidation.tint(edit.tint)
        try StoreSupport.save(context)
        return try snapshot(forward)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let forward = try StoreSupport.forward(in: context, id: id)
        context.delete(forward)
        try StoreSupport.save(context)
    }

    public func reorder(_ ids: [UUID]) throws -> [ForwardSnapshot] {
        let context = ModelContext(container)
        let forwards = try context.fetch(FetchDescriptor<Forward>())
        try StoreSupport.reorder(forwards, ids: ids, idOf: \.id, setIndex: { $0.sortIndex = $1 })
        try StoreSupport.save(context)
        return try list(folderID: nil)
    }

    public func setEnabled(_ enabled: Bool, for id: UUID) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let forward = try StoreSupport.forward(in: context, id: id)
        forward.enabled = enabled
        try StoreSupport.save(context)
        return try snapshot(forward)
    }

    public func markConnected(_ id: UUID) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let forward = try StoreSupport.forward(in: context, id: id)
        forward.lastConnectedAt = Date()
        try StoreSupport.save(context)
        return try snapshot(forward)
    }

    private func snapshot(_ forward: Forward) throws -> ForwardSnapshot {
        guard let rules = Forward.decodeRules(forward.rulesData) else {
            throw StoreError.rulesCorrupt
        }
        return ForwardSnapshot(
            id: forward.id,
            name: forward.name,
            kind: forward.kind,
            rules: rules,
            hostID: forward.host.id,
            hostLabel: forward.host.label,
            folderID: forward.folder?.id,
            folderName: forward.folder?.name,
            enabled: forward.enabled,
            autoStart: forward.autoStart,
            tint: forward.tint,
            sortIndex: forward.sortIndex,
            createdAt: forward.createdAt,
            lastConnectedAt: forward.lastConnectedAt
        )
    }

    @StoreActor
    private func hostChecked(in context: ModelContext, id: UUID) throws -> Host {
        let hosts = try context.fetch(FetchDescriptor<Host>())
        guard let host = hosts.first(where: { $0.id == id }) else {
            throw StoreError.unknownHost
        }
        return host
    }
}
