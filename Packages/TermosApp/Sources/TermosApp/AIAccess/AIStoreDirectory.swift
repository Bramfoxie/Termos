import Foundation
import Synchronization
import TermosAI
import TermosSession
import TermosStore

/// Hosts and host folders as agents see them, on the store.
///
/// Every method reads, checks visibility and writes in one synchronous step on the store
/// actor, so no edit by the user can fall between the check and the change.
public final class AIStoreDirectory: AIHostDirectory, AIGroupDirectory {
    private let hosts: any HostRepository
    private let folders: any FolderRepository
    private let forwards: any ForwardRepository
    private let defaults: AIPolicyDefaults
    private let recorder: AIActivityRecorder
    private let approveDeletion: @Sendable (AIHostDeletionApproval) async -> Bool
    private let changed: @Sendable () -> Void
    private let platforms: RemotePlatformBook?
    /// Folders created through this API. They stay assignable while they exist.
    private let createdGroups = Mutex<Set<UUID>>([])

    /// `approveDeletion` asks the user before every host deletion. `changed` runs after every
    /// write, so the app can reload what it shows. `platforms` gives the platform a connection
    /// last found for a host.
    public init(
        hosts: any HostRepository, folders: any FolderRepository,
        forwards: any ForwardRepository, defaults: AIPolicyDefaults, recorder: AIActivityRecorder,
        platforms: RemotePlatformBook? = nil,
        approveDeletion: @escaping @Sendable (AIHostDeletionApproval) async -> Bool,
        changed: @escaping @Sendable () -> Void
    ) {
        self.platforms = platforms
        self.hosts = hosts
        self.folders = folders
        self.forwards = forwards
        self.defaults = defaults
        self.recorder = recorder
        self.approveDeletion = approveDeletion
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

    public func moveHost(
        id: UUID, group: AIGroupChange, section: AISectionChange
    ) async throws(AIServiceFailure) -> AIHostEditOutcome {
        try await edited(.moveHost, id: id, edit: AIHostEdit(group: group, section: section))
    }

    /// Every deletion waits for the user's approval. The host is deleted only if it, its
    /// dependents and the forwards involved are still what the card showed.
    public func deleteHost(id: UUID) async throws(AIServiceFailure) -> Bool {
        let mark = recorder.start()
        guard let plan = try await isolatedDeletionPlan(id) else { return false }
        guard await approveDeletion(plan) else {
            recorder.record(.deleteHost, from: mark, hostID: id, hostLabel: plan.label, result: .rejected)
            throw .unavailable
        }
        guard try await isolatedDelete(id, expecting: plan) else {
            recorder.record(.deleteHost, from: mark, hostID: id, hostLabel: plan.label, result: .stale)
            throw .unavailable
        }
        recorder.record(.deleteHost, from: mark, hostID: id, hostLabel: plan.label, result: .succeeded)
        changed()
        return true
    }

    private func edited(_ action: AIActivityEntry.Action, id: UUID, edit: AIHostEdit) async throws(AIServiceFailure) -> AIHostEditOutcome {
        let mark = recorder.start()
        do throws(AIServiceFailure) {
            let outcome = try await isolatedUpdate(id, edit: edit)
            switch outcome {
            case .updated(let host):
                recorder.record(action, from: mark, hostID: id, hostLabel: host.label, detail: Self.address(host), result: .succeeded)
                changed()
            case .groupNotFound, .sectionNotFound:
                recorder.record(action, from: mark, hostID: id, hostLabel: "", result: .notFound)
            case .loginLocked:
                recorder.record(action, from: mark, hostID: id, hostLabel: "", result: .rejected)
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
            folderID: draft.groupID, username: draft.username,
            authMethod: AIAuthMethod.settable.contains(draft.authMethod) ? Self.method(draft.authMethod) : .ask,
            aiVisible: false)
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
        let sectionID: UUID?
        switch edit.section {
        case .unchanged: sectionID = folderID == host.folderID ? host.sectionID : nil
        case .clear: sectionID = nil
        case .section(let id):
            guard let folderID, let folder = try? folders.get(folderID), folder.section(id) != nil else {
                return .sectionNotFound
            }
            sectionID = id
        }
        let current = aiHost(host)
        // A credential never follows a host to a new endpoint: the key is dropped, a saved
        // password moves to the saved passwords without a host, and the user picks a login
        // again in the app.
        let detaches = edit.changesEndpoint(of: current)
        if let method = edit.authMethod {
            guard AIAuthMethod.settable.contains(method) else { return .loginLocked }
            if !detaches, method != current.authMethod, host.authMethod == .password || host.authMethod == .key {
                return .loginLocked
            }
        }
        if detaches, try hasHiddenDependent(of: id) { return .hostNotFound }
        var update = HostEdit(host)
        update.label = edit.label ?? host.label
        update.hostname = edit.hostname ?? host.hostname
        update.port = edit.port ?? host.port
        update.folderID = folderID
        update.sectionID = sectionID
        update.username = edit.username ?? host.username
        if detaches {
            update.authMethod = edit.authMethod.map(Self.method) ?? .ask
            update.keyID = nil
            update.password = host.hasPassword ? .detach : .keep
        } else if let method = edit.authMethod {
            update.authMethod = Self.method(method)
        }
        var updated = try Self.store { try hosts.update(id, update) }
        if let os = edit.operatingSystem, os != updated.detectedOS {
            updated = try Self.store { try hosts.recordDetectedOS(os, for: id) }
        }
        return .updated(aiHost(updated))
    }

    /// What deleting `id` changes, or nil when the host is hidden, missing, or a hidden host
    /// depends on it. Hidden dependents are never named.
    @StoreActor private func isolatedDeletionPlan(_ id: UUID) throws(AIServiceFailure) -> AIHostDeletionApproval? {
        guard let host = try visibleHost(id) else { return nil }
        guard let dependents = try visibleDependents(of: id) else { return nil }
        let all = try Self.store { try forwards.list(folderID: nil) }
        let dependentIDs = Set(dependents.map(\.id))
        return AIHostDeletionApproval(
            hostID: id, label: host.label, address: Self.address(aiHost(host)),
            dependentHosts: dependents.map { .init(id: $0.id, name: $0.label) },
            forwards: all.filter { $0.hostID == id }.map(Self.item),
            dependentForwards: all.filter { dependentIDs.contains($0.hostID) }.map(Self.item))
    }

    @StoreActor private func isolatedDelete(_ id: UUID, expecting plan: AIHostDeletionApproval) throws(AIServiceFailure) -> Bool {
        guard try isolatedDeletionPlan(id) == plan else { return false }
        try Self.store { try hosts.delete(id) }
        return true
    }

    @StoreActor private func hasHiddenDependent(of id: UUID) throws(AIServiceFailure) -> Bool {
        try visibleDependents(of: id) == nil
    }

    /// The hosts whose route passes through `id`, in route order, or nil when one is hidden.
    @StoreActor private func visibleDependents(of id: UUID) throws(AIServiceFailure) -> [HostSnapshot]? {
        let all = try Self.store { try hosts.list(folderID: nil) }
        let byParent = Dictionary(grouping: all, by: \.jumpHostID)
        var found: [HostSnapshot] = []
        var remaining = [id]
        var visited: Set<UUID> = []
        while !remaining.isEmpty {
            let parent = remaining.removeFirst()
            guard visited.insert(parent).inserted else { continue }
            for child in byParent[parent] ?? [] where child.id != id {
                if !child.aiVisible { return nil }
                if !visited.contains(child.id) {
                    found.append(child)
                    remaining.append(child.id)
                }
            }
        }
        return found
    }

    private static func item(_ forward: ForwardSnapshot) -> AIHostDeletionApproval.Item {
        guard forward.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .init(id: forward.id, name: forward.name)
        }
        let ports = forward.rules.map { String($0.listenPort) }.joined(separator: ", ")
        return .init(id: forward.id, name: "\(forward.hostLabel) \(ports)")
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
            return AIGroup(
                id: folder.id, name: folder.name, symbol: folder.symbol, visibleHostCount: count,
                sections: folder.sections.map { AIGroupSection(id: $0.id, name: $0.title) })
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
            var ungrouped = HostEdit(host)
            ungrouped.folderID = nil
            _ = try Self.store { try hosts.update(host.id, ungrouped) }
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
        AIHost(
            id: host.id, label: host.label, hostname: host.hostname, port: host.port, username: host.username,
            authMethod: Self.method(host.authMethod),
            groupID: host.folderID, groupName: host.folderName,
            sectionID: host.sectionID, sectionName: host.sectionTitle, operatingSystem: host.detectedOS,
            commandPolicy: AIPolicy.commandPolicy(host, defaults: defaults),
            platform: AIRemotePlatform(platforms?.platform(forHost: host.id)) ?? AIRemotePlatform(os: host.detectedOS))
    }

    static func method(_ method: HostAuthMethod) -> AIAuthMethod {
        switch method {
        case .ask: .ask
        case .password: .password
        case .key: .key
        case .agent: .agent
        }
    }

    static func method(_ method: AIAuthMethod) -> HostAuthMethod {
        switch method {
        case .ask: .ask
        case .password: .password
        case .key: .key
        case .agent: .agent
        }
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

extension AIRemotePlatform {
    /// Nil for an unknown platform.
    init?(_ platform: RemotePlatform?) {
        switch platform {
        case .posix: self = .posix
        case .windows(let host):
            let shell: AIRemoteShell = switch host.shell {
            case .cmd: .cmd
            case .powershell: .powershell
            case .pwsh: .pwsh
            }
            self = .windows(shell)
        case .unknown, nil: return nil
        }
    }

    /// The family a detected OS name implies, without the shell of a Windows host. Nil for an
    /// empty name.
    init?(os: String) {
        let name = os.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        self = name.hasPrefix("Windows") ? .windows(nil) : .posix
    }
}
