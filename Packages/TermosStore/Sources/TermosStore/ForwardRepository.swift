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
    public var tint: TintName?

    public init(
        id: UUID = UUID(),
        name: String,
        hostID: UUID,
        folderID: UUID? = nil,
        kind: ForwardKind,
        rules: [ForwardRule],
        enabled: Bool = false,
        autoStart: AutoStartPolicy = .followGlobal,
        tint: TintName? = nil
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
    public var tint: TintName?

    public init(
        name: String,
        hostID: UUID,
        folderID: UUID? = nil,
        kind: ForwardKind,
        rules: [ForwardRule],
        enabled: Bool = false,
        autoStart: AutoStartPolicy = .followGlobal,
        tint: TintName? = nil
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

    public init(container: ModelContainer) {
        self.container = container
    }

    public func list(folderID: UUID?) throws -> [ForwardSnapshot] {
        let context = ModelContext(container)
        let forwards = try context.fetch(FetchDescriptor<Forward>())
        return forwards
            .filter { folderID == nil || $0.folder?.id == folderID }
            .sorted { ($0.sortIndex, $0.createdAt, $0.id.uuidString) < ($1.sortIndex, $1.createdAt, $1.id.uuidString) }
            .map(Self.snapshot)
    }

    public func get(_ id: UUID) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        return Self.snapshot(try StoreSupport.forward(in: context, id: id))
    }

    public func create(_ input: NewForward) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let fields = try Fields(
            name: input.name, hostID: input.hostID, folderID: input.folderID,
            kind: input.kind, rules: input.rules, enabled: input.enabled,
            autoStart: input.autoStart, tint: input.tint, context: context)
        let forwards = try context.fetch(FetchDescriptor<Forward>())
        guard !forwards.contains(where: { $0.id == input.id }) else { throw StoreError.saveFailed }
        let forward = Forward(
            id: input.id, host: fields.host,
            sortIndex: StoreSupport.nextSortIndex(forwards.map(\.sortIndex)))
        fields.apply(to: forward)
        context.insert(forward)
        try StoreSupport.save(context)
        return Self.snapshot(forward)
    }

    public func update(_ id: UUID, _ edit: ForwardEdit) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let forward = try StoreSupport.forward(in: context, id: id)
        let fields = try Fields(
            name: edit.name, hostID: edit.hostID, folderID: edit.folderID,
            kind: edit.kind, rules: edit.rules, enabled: edit.enabled,
            autoStart: edit.autoStart, tint: edit.tint, context: context)
        fields.apply(to: forward)
        try StoreSupport.save(context)
        return Self.snapshot(forward)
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
        return Self.snapshot(forward)
    }

    public func markConnected(_ id: UUID) throws -> ForwardSnapshot {
        let context = ModelContext(container)
        let forward = try StoreSupport.forward(in: context, id: id)
        forward.lastConnectedAt = Date()
        try StoreSupport.save(context)
        return Self.snapshot(forward)
    }

    static func snapshot(_ forward: Forward) -> ForwardSnapshot {
        let decoded = Forward.decodeRules(forward.rulesData)
        return ForwardSnapshot(
            id: forward.id,
            name: forward.name,
            kind: forward.kind,
            rules: decoded ?? [],
            rulesCorrupt: decoded == nil,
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
    private static func hostChecked(in context: ModelContext, id: UUID) throws -> Host {
        let hosts = try context.fetch(FetchDescriptor<Host>())
        guard let host = hosts.first(where: { $0.id == id }) else {
            throw StoreError.unknownHost
        }
        return host
    }

    /// Validated fields shared by create and update.
    private struct Fields {
        let name: String
        let host: Host
        let folder: Folder?
        let kind: ForwardKind
        let rulesData: Data
        let enabled: Bool
        let autoStart: AutoStartPolicy
        let tint: TintName?

        @StoreActor
        init(
            name: String,
            hostID: UUID,
            folderID: UUID?,
            kind: ForwardKind,
            rules: [ForwardRule],
            enabled: Bool,
            autoStart: AutoStartPolicy,
            tint: TintName?,
            context: ModelContext
        ) throws {
            self.name = try StoreValidation.label(name)
            let validated = try StoreValidation.rules(rules, kind: kind)
            self.host = try LiveForwardRepository.hostChecked(in: context, id: hostID)
            self.folder = try StoreSupport.folderChecked(in: context, id: folderID, kind: .forwards)
            self.kind = kind
            guard let rulesData = Forward.encodeRules(validated) else { throw StoreError.saveFailed }
            self.rulesData = rulesData
            self.enabled = enabled
            self.autoStart = autoStart
            self.tint = tint
        }

        func apply(to forward: Forward) {
            forward.name = name
            forward.kind = kind
            forward.rulesData = rulesData
            forward.host = host
            forward.folder = folder
            forward.enabled = enabled
            forward.autoStart = autoStart
            forward.tint = tint
        }
    }
}
