import Foundation
import TermosStore

struct BackupValidation {
    let payload: BackupPayload
    let destination: LibraryArchive

    static func checkLimits(_ payload: BackupPayload) throws {
        guard payload.archive.records.count <= 20_000,
              payload.credentials.count <= 20_000, payload.hostKeys.count <= 20_000,
              payload.archive.forwards.allSatisfy({ $0.rules.count <= 1_024 }) else {
            throw BackupError.sizeLimit
        }
    }

    func preview(for mode: BackupApplyMode) -> BackupPreview {
        let archive = payload.archive
        let current = Set(destination.records.map(RecordID.init))
        let restored = archive.selected(for: mode, current: destination)
        let existingIdentities = indexed(destination.identities)
        let missingSecrets = restored.identities.filter { identity in
            guard identity.kind != .agent, payload.credentials[identity.id] == nil else { return false }
            let existing = existingIdentities[identity.id]
            return existing?.kind != identity.kind || existing?.hasSecret != true
        }
        return BackupPreview(
            newRecords: archive.records.filter { !current.contains(RecordID($0)) },
            existingRecords: archive.records.filter { current.contains(RecordID($0)) },
            identitiesWithoutSecrets: missingSecrets.map { BackupRecord(kind: .identity, id: $0.id, name: $0.name) },
            problems: fields() + relations(afterRestoring: restored),
            replacesSettings: mode == .replaceMatching
        )
    }

    private func fields() -> [BackupProblem] {
        let archive = payload.archive
        var problems: [BackupProblem] = []
        var ids = Set<RecordID>()
        for record in archive.records where !ids.insert(RecordID(record)).inserted {
            problems.append(.duplicateRecord(record.kind, record.id))
        }

        for folder in archive.folders {
            check(.folder, folder.id, order: folder.sortIndex, in: &problems) {
                try exact(folder.name, StoreValidation.label, .emptyLabel)
                guard !folder.symbol.isEmpty, folder.symbol == folder.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
                else { throw StoreError.invalidSymbol }
            }
        }
        for host in archive.hosts {
            check(.host, host.id, order: max(host.sortIndex, host.pinOrder), in: &problems) {
                try exact(host.label, StoreValidation.label, .emptyLabel)
                try exact(host.hostname, StoreValidation.hostname, .invalidHostname)
                try StoreValidation.port(host.port)
                try exact(host.usernameOverride, StoreValidation.username, .invalidUsername)
                _ = try StoreValidation.symbol(host.symbol)
                _ = try StoreValidation.paletteID(host.paletteID)
                try exact(host.fontFamily, StoreValidation.fontFamily, .invalidFontSize)
                _ = try StoreValidation.fontSize(host.fontSize)
            }
        }
        for identity in archive.identities {
            check(.identity, identity.id, order: identity.sortIndex, in: &problems) {
                try exact(identity.name, StoreValidation.label, .emptyLabel)
                try exact(identity.username, StoreValidation.username, .invalidUsername)
                if let secret = payload.credentials[identity.id] {
                    let secretKind: IdentityKind? = secret.password != nil ? .password : (secret.privateKey != nil ? .key : nil)
                    guard secretKind != nil, secret.username == identity.username,
                          secret.password == nil || secret.privateKey == nil,
                          identity.hasSecret, identity.hasPassphrase == (secret.passphrase != nil) else {
                        throw StoreError.secretNotAllowed
                    }
                    try StoreValidation.identitySecrets(
                        kind: identity.kind, secretKind: secretKind, hasPassphrase: secret.passphrase != nil
                    )
                    if let privateKey = secret.privateKey { try StoreValidation.privateKeyText(privateKey) }
                }
                guard !identity.hasPassphrase || (identity.kind == .key && identity.hasSecret) else {
                    throw StoreError.passphraseNotAllowed
                }
                guard identity.kind != .agent || !identity.hasSecret else { throw StoreError.secretNotAllowed }
            }
        }
        for forward in archive.forwards {
            check(.forward, forward.id, order: forward.sortIndex, in: &problems) {
                try exact(forward.name, StoreValidation.label, .emptyLabel)
                guard !forward.rulesCorrupt, Set(forward.rules.map(\.id)).count == forward.rules.count else {
                    throw StoreError.rulesCorrupt
                }
                guard try StoreValidation.rules(forward.rules, kind: forward.kind) == forward.rules else {
                    throw StoreError.incompleteRule
                }
            }
        }
        for route in archive.routes {
            check(.route, route.id, order: route.sortIndex, in: &problems) {
                try exact(route.name, StoreValidation.routeName, .invalidRouteName)
                switch route.destinationKind {
                case .host:
                    guard route.hostID != nil, route.address.isEmpty else { throw StoreError.invalidRouteDestination }
                case .address:
                    guard route.hostID == nil else { throw StoreError.invalidRouteDestination }
                    try exact(route.address, StoreValidation.routeAddress, .invalidRouteDestination)
                }
            }
        }

        if !Set(payload.credentials.keys).isSubset(of: Set(archive.identities.map(\.id))) {
            problems.append(.invalidCredentials)
        }
        if !validHostKeys() { problems.append(.invalidHostKeys) }
        if !payload.settings.isValid { problems.append(.invalidSettings) }
        return problems
    }

    private func validHostKeys() -> Bool {
        let endpoints = Set(payload.archive.hosts.map(BackupEndpoint.init))
        var keys: [BackupEndpoint: Set<String>] = [:]
        return payload.hostKeys.allSatisfy { key in
            endpoints.contains(key.endpoint) && !key.endpoint.hostname.contains("%") && key.isValid && keys[key.endpoint, default: []].insert(key.algorithm).inserted
        }
    }

    private func relations(afterRestoring restored: LibraryArchive) -> [BackupProblem] {
        let folders = indexed(destination.folders + restored.folders)
        let hosts = indexed(destination.hosts + restored.hosts)
        let identities = Set((destination.identities + restored.identities).map(\.id))
        let forwards = indexed(destination.forwards + restored.forwards)
        let cyclic = cyclicHostChains(in: hosts)
        let restoredHosts = Set(restored.hosts.map(\.id))
        let restoredFolders = Set(restored.folders.map(\.id))
        var problems: [BackupProblem] = []

        for host in hosts.values where restoredHosts.contains(host.id)
            || host.folderID.map(restoredFolders.contains) == true {
            if let id = host.folderID, folders[id]?.kind != .hosts {
                problems.append(.invalidRecord(.host, host.id, folders[id] == nil ? .unknownFolder : .folderKindMismatch))
            }
            if let id = host.identityID, !identities.contains(id) {
                problems.append(.invalidRecord(.host, host.id, .unknownIdentity))
            }
            if let id = host.jumpHostID, hosts[id] == nil {
                problems.append(.invalidRecord(.host, host.id, .unknownHost))
            }
            if cyclic.contains(host.id) { problems.append(.invalidRecord(.host, host.id, .jumpHostCycle)) }
        }
        let restoredForwards = Set(restored.forwards.map(\.id))
        for forward in forwards.values where restoredForwards.contains(forward.id)
            || forward.folderID.map(restoredFolders.contains) == true {
            if hosts[forward.hostID] == nil {
                problems.append(.invalidRecord(.forward, forward.id, .unknownHost))
            }
            if let id = forward.folderID, folders[id]?.kind != .forwards {
                problems.append(.invalidRecord(.forward, forward.id, folders[id] == nil ? .unknownFolder : .folderKindMismatch))
            }
        }
        for route in restored.routes where route.hostID.map({ hosts[$0] == nil }) == true {
            problems.append(.invalidRecord(.route, route.id, .unknownHost))
        }
        return problems
    }

    private func cyclicHostChains(in hosts: [UUID: HostSnapshot]) -> Set<UUID> {
        var checked = Set<UUID>()
        var cyclic = Set<UUID>()
        for id in hosts.keys where !checked.contains(id) {
            var chain = Set<UUID>()
            var next: UUID? = id
            while let current = next {
                if cyclic.contains(current) || chain.contains(current) {
                    cyclic.formUnion(chain)
                    break
                }
                if checked.contains(current) { break }
                chain.insert(current)
                next = hosts[current]?.jumpHostID
            }
            checked.formUnion(chain)
        }
        return cyclic
    }

    private func check(
        _ kind: BackupRecord.Kind, _ id: UUID, order: Int, in problems: inout [BackupProblem], _ validate: () throws -> Void
    ) {
        if order == Int.max { problems.append(.invalidOrder(kind, id)) }
        do { try validate() }
        catch { problems.append(.invalidRecord(kind, id, (error as? StoreError) ?? .saveFailed)) }
    }

    private func exact<T: Equatable>(_ value: T, _ normalize: (T) throws -> T, _ error: StoreError) throws {
        guard try normalize(value) == value else { throw error }
    }

    private func indexed<T: Identifiable>(_ records: [T]) -> [UUID: T] where T.ID == UUID {
        Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, incoming in incoming })
    }
}

private struct RecordID: Hashable {
    let kind: BackupRecord.Kind
    let id: UUID

    init(_ record: BackupRecord) {
        self.kind = record.kind
        self.id = record.id
    }
}

extension LibraryArchive {
    var records: [BackupRecord] {
        folders.map { BackupRecord(kind: .folder, id: $0.id, name: $0.name) }
            + hosts.map { BackupRecord(kind: .host, id: $0.id, name: $0.label) }
            + identities.map { BackupRecord(kind: .identity, id: $0.id, name: $0.name) }
            + forwards.map { BackupRecord(kind: .forward, id: $0.id, name: $0.name) }
            + routes.map { BackupRecord(kind: .route, id: $0.id, name: $0.name.isEmpty ? destination(of: $0) : $0.name) }
    }

    /// Empty for a route to a host the archive does not contain.
    private func destination(of route: ArchivedRoute) -> String {
        switch route.destinationKind {
        case .address: route.address
        case .host: hosts.first { $0.id == route.hostID }?.label ?? ""
        }
    }

    var ordered: LibraryArchive {
        LibraryArchive(
            folders: folders.sorted { $0.id.uuidString < $1.id.uuidString },
            hosts: hosts.sorted { $0.id.uuidString < $1.id.uuidString },
            identities: identities.sorted { $0.id.uuidString < $1.id.uuidString },
            forwards: forwards.sorted { $0.id.uuidString < $1.id.uuidString },
            routes: routes.sorted { $0.id.uuidString < $1.id.uuidString }
        )
    }

    func selected(for mode: BackupApplyMode, current: LibraryArchive) -> LibraryArchive {
        guard mode == .addMissing else { return self }
        return LibraryArchive(
            folders: missing(folders, from: current.folders),
            hosts: missing(hosts, from: current.hosts),
            identities: missing(identities, from: current.identities),
            forwards: missing(forwards, from: current.forwards),
            routes: missing(routes, from: current.routes)
        )
    }

    private func missing<T: Identifiable>(_ incoming: [T], from current: [T]) -> [T] {
        let ids = Set(current.map(\.id))
        return incoming.filter { !ids.contains($0.id) }
    }
}
