import Foundation
import SwiftData

/// What a host edit does with the host's saved password.
public enum HostPasswordChange: Sendable, Equatable {
    case keep
    case set(String)
    /// Deletes the saved password.
    case remove
    /// Moves the saved password to the saved passwords that belong to no host.
    case detach
}

extension HostPasswordChange: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case .keep: "keep"
        case .set: "set(<redacted>)"
        case .remove: "remove"
        case .detach: "detach"
        }
    }

    public var debugDescription: String { description }
}

public struct NewHost: Sendable {
    public var id: UUID
    public var label: String
    public var hostname: String
    public var port: Int
    public var folderID: UUID?
    /// A section of the folder, or nil.
    public var sectionID: UUID?
    public var username: String
    public var authMethod: HostAuthMethod
    /// The shared key; read only for `.key`.
    public var keyID: UUID?
    /// The password to save; allowed only for `.password`.
    public var password: String?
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
        sectionID: UUID? = nil,
        username: String = "",
        authMethod: HostAuthMethod = .ask,
        keyID: UUID? = nil,
        password: String? = nil,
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
        self.sectionID = sectionID
        self.username = username
        self.authMethod = authMethod
        self.keyID = keyID
        self.password = password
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
    /// A section of `folderID`, or nil. A section of the host's previous folder is dropped when
    /// the edit moves the host to another folder.
    public var sectionID: UUID?
    public var username: String
    public var authMethod: HostAuthMethod
    /// The shared key; read only for `.key`.
    public var keyID: UUID?
    public var password: HostPasswordChange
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
        sectionID: UUID? = nil,
        username: String = "",
        authMethod: HostAuthMethod = .ask,
        keyID: UUID? = nil,
        password: HostPasswordChange = .keep,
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
        self.sectionID = sectionID
        self.username = username
        self.authMethod = authMethod
        self.keyID = keyID
        self.password = password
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
            sectionID: host.sectionID,
            username: host.username,
            authMethod: host.authMethod,
            keyID: host.keyID,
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
        take(\.sectionID, of: draft, changedSince: original)
        take(\.username, of: draft, changedSince: original)
        take(\.authMethod, of: draft, changedSince: original)
        take(\.keyID, of: draft, changedSince: original)
        take(\.password, of: draft, changedSince: original)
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
            sectionID: edit.sectionID,
            username: edit.username,
            authMethod: edit.authMethod,
            keyID: edit.keyID,
            password: { if case .set(let value) = edit.password { return value } else { return nil } }(),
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
    /// Puts the host in `sectionID`, a section of its folder, or in no section.
    @StoreActor func setSection(_ sectionID: UUID?, for id: UUID) throws -> HostSnapshot
    @StoreActor func connectionSecrets(for id: UUID) throws -> HostConnectionSecrets
    /// The host's saved password, read for the user to view. Nil when none is saved.
    @StoreActor func password(for id: UUID) throws -> String?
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
            folderID: input.folderID, sectionID: input.sectionID, current: nil,
            username: input.username, authMethod: input.authMethod,
            keyID: input.keyID, password: input.password.map(HostPasswordChange.set) ?? .keep,
            jumpHostID: input.jumpHostID,
            symbol: input.symbol, tint: input.tint, paletteID: input.paletteID,
            fontFamily: input.fontFamily, fontSize: input.fontSize,
            startupCommand: input.startupCommand, aiVisible: input.aiVisible,
            aiConfirmation: input.aiConfirmation, aiTab: input.aiTab,
            context: context, hosts: hosts)
        let host = Host(id: input.id, sortIndex: StoreSupport.nextSortIndex(hosts.map(\.sortIndex)))
        try commit(fields, to: host, inserting: true, in: context)
        return HostSnapshot(host)
    }

    public func update(_ id: UUID, _ edit: HostEdit) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        if !host.isCredentialMigrated {
            try CredentialMigration.migrateForEdit(host, store: secrets, in: context)
        }
        let hosts = try context.fetch(FetchDescriptor<Host>())
        let fields = try Fields(
            hostID: id, label: edit.label, hostname: edit.hostname, port: edit.port,
            folderID: edit.folderID, sectionID: edit.sectionID, current: host,
            username: edit.username, authMethod: edit.authMethod,
            keyID: edit.keyID, password: edit.password, jumpHostID: edit.jumpHostID,
            symbol: edit.symbol, tint: edit.tint, paletteID: edit.paletteID,
            fontFamily: edit.fontFamily, fontSize: edit.fontSize,
            startupCommand: edit.startupCommand, aiVisible: edit.aiVisible,
            aiConfirmation: edit.aiConfirmation, aiTab: edit.aiTab,
            context: context, hosts: hosts)
        try commit(fields, to: host, inserting: false, in: context)
        return HostSnapshot(host)
    }

    /// Writes a new password first, then the record, then deletes the password it replaced.
    @StoreActor
    private func commit(_ fields: Fields, to host: Host, inserting: Bool, in context: ModelContext) throws {
        var staged: UUID?
        if case .set(let value) = fields.password {
            staged = try StoreSupport.stageSecret(value, store: secrets, in: context)
        }
        let previous = host.passwordRef
        let previousLogin = (label: host.label, username: host.effectiveUsername)
        fields.apply(to: host)
        var retired: [UUID] = []
        if let staged {
            host.passwordRef = staged
            if let previous { retired.append(previous) }
        } else if let previous, fields.password == .detach {
            host.passwordRef = nil
            context.insert(SavedPassword(name: previousLogin.label, username: previousLogin.username, secretRef: previous))
        } else if let previous, fields.authMethod != .password || fields.password == .remove {
            host.passwordRef = nil
            retired.append(previous)
        }
        if inserting { context.insert(host) }
        StoreSupport.insertLedger(retired, state: .retired, in: context)
        if let staged { try StoreSupport.removeLedger([staged], in: context) }
        do {
            try StoreSupport.save(context)
        } catch {
            if let staged { StoreSupport.discardStaged([staged], store: secrets, in: context) }
            throw error
        }
        try StoreSupport.deleteRetired(retired, store: secrets, in: context)
    }

    public func delete(_ id: UUID) throws {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        let retired = [host.passwordRef].compactMap { $0 }
        StoreSupport.insertLedger(retired, state: .retired, in: context)
        context.delete(host)
        try StoreSupport.save(context)
        try StoreSupport.deleteRetired(retired, store: secrets, in: context)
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

    public func setSection(_ sectionID: UUID?, for id: UUID) throws -> HostSnapshot {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        host.section = try StoreSupport.sectionChecked(in: context, id: sectionID, folder: host.folder)
        try StoreSupport.save(context)
        return HostSnapshot(host)
    }

    public func connectionSecrets(for id: UUID) throws -> HostConnectionSecrets {
        let context = ModelContext(container)
        let host = try StoreSupport.host(in: context, id: id)
        var password: String?
        var keySecrets: KeySecrets?
        switch host.authMethod {
        case .password:
            password = try loadPassword(of: host)
        case .key:
            if let key = host.key { keySecrets = try StoreSupport.keySecrets(for: key, store: secrets) }
        case .agent, .ask:
            break
        }
        return HostConnectionSecrets(
            host: HostSnapshot(host),
            username: host.effectiveUsername,
            password: password,
            privateKey: keySecrets?.privateKey,
            passphrase: keySecrets?.passphrase
        )
    }

    public func password(for id: UUID) throws -> String? {
        let context = ModelContext(container)
        return try loadPassword(of: StoreSupport.host(in: context, id: id))
    }

    @StoreActor
    private func loadPassword(of host: Host) throws -> String? {
        guard let ref = host.effectivePasswordRef else { return nil }
        guard let value = try secrets.load(ref) else { throw StoreError.secretMissing }
        return value
    }

    @StoreActor
    private static func keyChecked(in context: ModelContext, id: UUID?, method: HostAuthMethod) throws -> Identity? {
        guard method == .key else { return nil }
        guard let id else { throw StoreError.unknownKey }
        do {
            return try StoreSupport.key(in: context, id: id)
        } catch StoreError.recordNotFound {
            throw StoreError.unknownKey
        }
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
        let section: FolderSection?
        let username: String
        let authMethod: HostAuthMethod
        let key: Identity?
        let password: HostPasswordChange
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
            sectionID: UUID?,
            current: Host?,
            username: String,
            authMethod: HostAuthMethod,
            keyID: UUID?,
            password: HostPasswordChange,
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
            let folder = try StoreSupport.folderChecked(in: context, id: folderID, kind: .hosts)
            self.folder = folder
            if let current, let sectionID, current.section?.id == sectionID, current.folder?.id != folder?.id {
                // The host moves to another folder; its old section stays behind.
                self.section = nil
            } else {
                self.section = try StoreSupport.sectionChecked(in: context, id: sectionID, folder: folder)
            }
            self.key = try LiveHostRepository.keyChecked(in: context, id: keyID, method: authMethod)
            self.jumpHost = try LiveHostRepository.jumpHostChecked(
                in: context, id: jumpHostID, hostID: hostID, hosts: hosts)
            self.label = try StoreValidation.label(label)
            self.hostname = try StoreValidation.hostname(hostname)
            self.port = try StoreValidation.port(port)
            self.username = try StoreValidation.username(username)
            if case .set(let value) = password {
                guard authMethod == .password else { throw StoreError.secretNotAllowed }
                guard !value.isEmpty else { throw StoreError.secretRequired }
            }
            self.authMethod = authMethod
            self.password = password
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
            host.section = section
            host.username = username
            host.authMethodRaw = authMethod.rawValue
            // A password or agent identity of schema version 3 stays attached until
            // CredentialMigration retires it, so the migration still sees it as used.
            if key != nil || host.identity?.kind == .key { host.identity = key }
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
