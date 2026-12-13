import Foundation
import Synchronization
import TermosAI
import TermosStore

/// Hosts and host folders as agents see them, on the store.
///
/// Every method reads, checks visibility and writes in one synchronous step on the store
/// actor, so no edit by the user can fall between the check and the change.
public final class AIStoreDirectory: AIHostDirectory, AIGroupDirectory {
    private let hosts: any HostRepository
    private let identities: any IdentityRepository
    private let folders: any FolderRepository
    private let defaults: AIPolicyDefaults
    private let recorder: AIActivityRecorder
    private let changed: @Sendable () -> Void
    /// Folders created through this API. They stay assignable while they exist.
    private let createdGroups = Mutex<Set<UUID>>([])

    /// `changed` runs after every write, so the app can reload what it shows.
    public init(
        hosts: any HostRepository, identities: any IdentityRepository, folders: any FolderRepository,
        defaults: AIPolicyDefaults, recorder: AIActivityRecorder, changed: @escaping @Sendable () -> Void
    ) {
        self.hosts = hosts
        self.identities = identities
        self.folders = folders
        self.defaults = defaults
        self.recorder = recorder
        self.changed = changed
    }

    public func listHosts() async throws(AIServiceFailure) -> [AIHost] {
        try await isolatedListHosts()
    }

    public func host(id: UUID) async throws(AIServiceFailure) -> AIHost? {
        let mark = recorder.start()
        let host = try await isolatedHost(id)
        if let host {
            recorder.record(.readHost, from: mark, hostID: id, hostLabel: host.label, result: .succeeded)
        }
        return host
    }

    public func createHost(_ draft: AINewHost) async throws(AIServiceFailure) -> AICreateHostOutcome {
        let mark = recorder.start()
        do throws(AIServiceFailure) {
            let outcome = try await isolatedCreate(draft)
            if case .created(let created) = outcome {
                recorder.record(.createHost, from: mark, hostID: created.host.id, hostLabel: created.host.label,
                                detail: Self.address(created.host), result: .succeeded)
                changed()
            } else {
                recorder.record(.createHost, from: mark, hostID: nil, hostLabel: draft.label, result: .notFound)
            }
            return outcome
        } catch {
            recorder.record(.createHost, from: mark, hostID: nil, hostLabel: draft.label, result: .failed(error))
            throw error
        }
    }

    public func updateHost(id: UUID, edit: AIHostEdit) async throws(AIServiceFailure) -> AIHostEditOutcome {
        try await edited(.updateHost, id: id, edit: edit)
    }

    public func moveHost(id: UUID, group: AIGroupChange) async throws(AIServiceFailure) -> AIHostEditOutcome {
        try await edited(.moveHost, id: id, edit: AIHostEdit(group: group))
    }

    public func deleteHost(id: UUID) async throws(AIServiceFailure) -> Bool {
        let mark = recorder.start()
        let label = try await isolatedDelete(id)
        if let label {
            recorder.record(.deleteHost, from: mark, hostID: id, hostLabel: label, result: .succeeded)
            changed()
        }
        return label != nil
    }

    private func edited(_ action: AIActivityEntry.Action, id: UUID, edit: AIHostEdit) async throws(AIServiceFailure) -> AIHostEditOutcome {
        let mark = recorder.start()
        do throws(AIServiceFailure) {
            let outcome = try await isolatedUpdate(id, edit: edit)
            switch outcome {
            case .updated(let host):
                recorder.record(action, from: mark, hostID: id, hostLabel: host.label, detail: Self.address(host), result: .succeeded)
                changed()
            case .groupNotFound:
                recorder.record(action, from: mark, hostID: id, hostLabel: "", result: .notFound)
            case .hostNotFound:
                break
            }
            return outcome
        } catch {
            recorder.record(action, from: mark, hostID: id, hostLabel: "", result: .failed(error))
            throw error
        }
    }

    @StoreActor private func isolatedListHosts() throws(AIServiceFailure) -> [AIHost] {
        let all = try Self.store { try hosts.list(folderID: nil) }
        return all.filter(\.aiVisible).map(aiHost)
    }

    @StoreActor private func isolatedHost(_ id: UUID) throws(AIServiceFailure) -> AIHost? {
        guard let host = try visibleHost(id) else { return nil }
        return aiHost(host)
    }

    @StoreActor private func isolatedCreate(_ draft: AINewHost) throws(AIServiceFailure) -> AICreateHostOutcome {
        if let group = draft.groupID, try !isAssignable(group) { return .groupNotFound }
        let label = draft.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let input = NewHost(
            label: label.isEmpty ? draft.hostname : label, hostname: draft.hostname, port: draft.port,
            folderID: draft.groupID, identityID: nil, usernameOverride: draft.username, aiVisible: false)
        let created = try Self.store { try hosts.create(input) }
        return .created(AICreatedHost(host: aiHost(created), exposedToAI: created.aiVisible))
    }

    @StoreActor private func isolatedUpdate(_ id: UUID, edit: AIHostEdit) throws(AIServiceFailure) -> AIHostEditOutcome {
        guard let host = try visibleHost(id) else { return .hostNotFound }
        let folderID: UUID?
        switch edit.group {
        case .unchanged: folderID = host.folderID
        case .ungroup: folderID = nil
        case .group(let group):
            guard try isAssignable(group) else { return .groupNotFound }
            folderID = group
        }
        let current = aiHost(host)
        // A credential never follows a host to a new endpoint: the identity is detached and
        // the user attaches one again in the app.
        let detaches = edit.changesEndpoint(of: current)
        if detaches, try hasHiddenDependent(of: id) { return .hostNotFound }
        let username = edit.username ?? (detaches ? current.username : host.usernameOverride)
        let update = HostEdit(
            label: edit.label ?? host.label, hostname: edit.hostname ?? host.hostname, port: edit.port ?? host.port,
            folderID: folderID, identityID: detaches ? nil : host.identityID, usernameOverride: username,
            jumpHostID: host.jumpHostID, symbol: host.symbol, tint: host.tint, paletteID: host.paletteID,
            fontFamily: host.fontFamily, fontSize: host.fontSize, startupCommand: host.startupCommand,
            aiVisible: host.aiVisible, aiConfirmation: host.aiConfirmation, aiTab: host.aiTab)
        var updated = try Self.store { try hosts.update(id, update) }
        if let os = edit.operatingSystem, os != updated.detectedOS {
            updated = try Self.store { try hosts.recordDetectedOS(os, for: id) }
        }
        return .updated(aiHost(updated))
    }

    @StoreActor private func isolatedDelete(_ id: UUID) throws(AIServiceFailure) -> String? {
        guard let host = try visibleHost(id) else { return nil }
        guard try !hasHiddenDependent(of: id) else { return nil }
        try Self.store { try hosts.delete(id) }
        return host.label
    }

    @StoreActor private func hasHiddenDependent(of id: UUID) throws(AIServiceFailure) -> Bool {
        let all = try Self.store { try hosts.list(folderID: nil) }
        let byParent = Dictionary(grouping: all, by: \.jumpHostID)
        var remaining = [id]
        var visited: Set<UUID> = []
        while let parent = remaining.popLast(), visited.insert(parent).inserted {
            for child in byParent[parent] ?? [] {
                if !child.aiVisible { return true }
                remaining.append(child.id)
            }
        }
        return false
    }

    public func listGroups() async throws(AIServiceFailure) -> [AIGroup] {
        try await isolatedListGroups()
    }

    public func createGroup(_ draft: AINewGroup) async throws(AIServiceFailure) -> AIGroup {
        let mark = recorder.start()
        do throws(AIServiceFailure) {
            let group = try await isolatedCreateGroup(draft)
            recorder.record(.createGroup, from: mark, hostID: nil, hostLabel: "", detail: group.name, result: .succeeded)
            changed()
            return group
        } catch {
            recorder.record(.createGroup, from: mark, hostID: nil, hostLabel: "", detail: draft.name, result: .failed(error))
            throw error
        }
    }

    public func deleteGroup(id: UUID) async throws(AIServiceFailure) -> Bool {
        let mark = recorder.start()
        let name = try await isolatedDeleteGroup(id)
        if let name {
            recorder.record(.deleteGroup, from: mark, hostID: nil, hostLabel: "", detail: name, result: .succeeded)
            changed()
        }
        return name != nil
    }

    @StoreActor private func isolatedListGroups() throws(AIServiceFailure) -> [AIGroup] {
        let all = try Self.store { try hosts.list(folderID: nil) }
        let groups = try Self.store { try folders.list(kind: .hosts) }
        let created = createdGroups.withLock { $0 }
        return groups.compactMap { folder in
            let count = all.filter { $0.folderID == folder.id && $0.aiVisible }.count
            guard count > 0 || created.contains(folder.id) else { return nil }
            return AIGroup(id: folder.id, name: folder.name, symbol: folder.symbol, visibleHostCount: count)
        }
    }

    @StoreActor private func isolatedCreateGroup(_ draft: AINewGroup) throws(AIServiceFailure) -> AIGroup {
        let symbol = (try? StoreValidation.symbol(draft.symbol)).flatMap { $0 } ?? "folder.fill"
        let folder = try Self.store { try folders.create(NewFolder(name: draft.name, symbol: symbol, kind: .hosts)) }
        createdGroups.withLock { _ = $0.insert(folder.id) }
        return AIGroup(id: folder.id, name: folder.name, symbol: folder.symbol, visibleHostCount: 0)
    }

    @StoreActor private func isolatedDeleteGroup(_ id: UUID) throws(AIServiceFailure) -> String? {
        guard try isAssignable(id), let folder = try? folders.get(id) else { return nil }
        let members = try Self.store { try hosts.list(folderID: id) }
        for host in members where host.aiVisible {
            _ = try Self.store { try hosts.update(host.id, Self.edit(host, folderID: nil)) }
        }
        if members.allSatisfy(\.aiVisible) {
            try Self.store { try folders.delete(id) }
            createdGroups.withLock { _ = $0.remove(id) }
        }
        return folder.name
    }

    @StoreActor private func visibleHost(_ id: UUID) throws(AIServiceFailure) -> HostSnapshot? {
        do {
            let host = try hosts.get(id)
            return host.aiVisible ? host : nil
        } catch StoreError.recordNotFound {
            return nil
        } catch {
            throw .unavailable
        }
    }

    /// A host folder that holds an agent-visible host or was created through this API.
    @StoreActor private func isAssignable(_ id: UUID) throws(AIServiceFailure) -> Bool {
        guard let folder = try? folders.get(id), folder.kind == .hosts else { return false }
        if createdGroups.withLock({ $0.contains(id) }) { return true }
        return try Self.store { try hosts.list(folderID: id) }.contains(where: \.aiVisible)
    }

    @StoreActor private func aiHost(_ host: HostSnapshot) -> AIHost {
        let override = host.usernameOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = override.isEmpty ? (host.identityID.flatMap { try? identities.get($0) }?.username ?? "") : override
        return AIHost(
            id: host.id, label: host.label, hostname: host.hostname, port: host.port, username: username,
            groupID: host.folderID, groupName: host.folderName, operatingSystem: host.detectedOS,
            commandPolicy: AIPolicy.commandPolicy(host, defaults: defaults))
    }

    static func edit(_ host: HostSnapshot, folderID: UUID?) -> HostEdit {
        HostEdit(
            label: host.label, hostname: host.hostname, port: host.port, folderID: folderID,
            identityID: host.identityID, usernameOverride: host.usernameOverride, jumpHostID: host.jumpHostID,
            symbol: host.symbol, tint: host.tint, paletteID: host.paletteID, fontFamily: host.fontFamily,
            fontSize: host.fontSize, startupCommand: host.startupCommand, aiVisible: host.aiVisible,
            aiConfirmation: host.aiConfirmation, aiTab: host.aiTab)
    }

    static func address(_ host: AIHost) -> String {
        let base = host.username.isEmpty ? host.hostname : "\(host.username)@\(host.hostname)"
        return host.port == 22 ? base : "\(base):\(host.port)"
    }

    private static func store<T>(_ body: () throws -> T) throws(AIServiceFailure) -> T {
        do {
            return try body()
        } catch {
            throw .unavailable
        }
    }
}
