import Foundation
import TermosStore

struct BackupValidation {
    let payload: BackupPayload
    let destination: LibraryArchive

    static func checkLimits(_ payload: BackupPayload) throws {
        guard payload.archive.records.count <= 20_000,
              payload.archive.folders.reduce(0, { $0 + $1.sections.count }) <= 20_000,
              payload.secrets.count <= 60_000, payload.hostKeys.count <= 20_000,
              payload.archive.forwards.allSatisfy({ $0.rules.count <= 1_024 }) else {
            throw BackupError.sizeLimit
        }
    }

    func preview(for mode: BackupApplyMode) -> BackupPreview {
        let archive = payload.archive
        let current = Set(destination.records.map(RecordID.init))
        let restored = archive.selected(for: mode, current: destination)
        return BackupPreview(
            newRecords: archive.records.filter { !current.contains(RecordID($0)) },
            existingRecords: archive.records.filter { current.contains(RecordID($0)) },
            recordsWithoutSecrets: missingSecrets(after: restored),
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

        var sectionIDs = Set<UUID>()
        for folder in archive.folders {
            let order = folder.sections.map(\.sortIndex).reduce(folder.sortIndex, max)
            check(.folder, folder.id, order: order, in: &problems) {
                try exact(folder.name, StoreValidation.label, .emptyLabel)
                guard !folder.symbol.isEmpty, folder.symbol == folder.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
                else { throw StoreError.invalidSymbol }
                guard folder.sections.isEmpty || folder.kind == .hosts else { throw StoreError.folderKindMismatch }
                for section in folder.sections {
                    try exact(section.title, StoreValidation.label, .emptyLabel)
                }
            }
            if !folder.sections.allSatisfy({ sectionIDs.insert($0.id).inserted }) {
                problems.append(.duplicateRecord(.folder, folder.id))
            }
        }
        let foldersInFile = Dictionary(archive.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for host in archive.hosts {
            check(.host, host.id, order: max(host.sortIndex, host.pinOrder), in: &problems) {
                try exact(host.label, StoreValidation.label, .emptyLabel)
                try exact(host.hostname, StoreValidation.hostname, .invalidHostname)
                try StoreValidation.port(host.port)
                try exact(host.username, StoreValidation.username, .invalidUsername)
                guard (host.keyID != nil) == (host.authMethod == .key) else { throw StoreError.unknownKey }
                if let password = payload.secrets.hostPasswords[host.id] {
                    guard host.hasPassword, !password.isEmpty else { throw StoreError.secretNotAllowed }
                }
                guard !host.hasPassword || host.authMethod == .password else { throw StoreError.secretNotAllowed }
                if let section = host.sectionID {
                    // A folder that is not in the file keeps its own sections; the restore puts the
                    // host in no section when the section is not one of them.
                    guard let folder = host.folderID else { throw StoreError.unknownSection }
                    if let record = foldersInFile[folder], record.section(section) == nil {
                        throw StoreError.unknownSection
                    }
                }
                _ = try StoreValidation.symbol(host.symbol)
                _ = try StoreValidation.paletteID(host.paletteID)
                try exact(host.fontFamily, StoreValidation.fontFamily, .invalidFontSize)
                _ = try StoreValidation.fontSize(host.fontSize)
            }
        }
        for key in archive.keys {
            check(.key, key.id, order: key.sortIndex, in: &problems) {
                try exact(key.name, StoreValidation.label, .emptyLabel)
                if let secret = payload.secrets.keys[key.id] {
                    guard key.hasPrivateKey, key.hasPassphrase == (secret.passphrase != nil) else {
                        throw StoreError.secretNotAllowed
                    }
                    try StoreValidation.privateKeyText(secret.privateKey)
                }
                guard !key.hasPassphrase || key.hasPrivateKey else { throw StoreError.passphraseNotAllowed }
            }
        }
        for entry in archive.savedPasswords {
            check(.savedPassword, entry.id, order: 0, in: &problems) {
                try exact(entry.name, StoreValidation.label, .emptyLabel)
                try exact(entry.username, StoreValidation.username, .invalidUsername)
                if let password = payload.secrets.savedPasswords[entry.id] {
                    guard entry.hasSecret, !password.isEmpty else { throw StoreError.secretNotAllowed }
                }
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

        let secrets = payload.secrets
        if !Set(secrets.hostPasswords.keys).isSubset(of: Set(archive.hosts.map(\.id)))
            || !Set(secrets.keys.keys).isSubset(of: Set(archive.keys.map(\.id)))
            || !Set(secrets.savedPasswords.keys).isSubset(of: Set(archive.savedPasswords.map(\.id))) {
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
        let keys = Set((destination.keys + restored.keys).map(\.id))
        let forwards = indexed(destination.forwards + restored.forwards)
        let cyclic = StoreValidation.cyclicJumpChains(from: hosts.keys, in: hosts.compactMapValues(\.jumpHostID))
        let restoredHosts = Set(restored.hosts.map(\.id))
        let restoredFolders = Set(restored.folders.map(\.id))
        var problems: [BackupProblem] = []

        for host in hosts.values where restoredHosts.contains(host.id)
            || host.folderID.map(restoredFolders.contains) == true {
            if let id = host.folderID, folders[id]?.kind != .hosts {
                problems.append(.invalidRecord(.host, host.id, folders[id] == nil ? .unknownFolder : .folderKindMismatch))
            }
            if let id = host.keyID, !keys.contains(id) {
                problems.append(.invalidRecord(.host, host.id, .unknownKey))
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

    private func missingSecrets(after restored: LibraryArchive) -> [BackupRecord] {
        let secrets = payload.secrets
        let hosts = indexed(destination.hosts)
        let keys = indexed(destination.keys)
        let saved = indexed(destination.savedPasswords)
        let missingKeys = restored.keys.filter { secrets.keys[$0.id] == nil && keys[$0.id]?.hasPrivateKey != true }
        let missingPasswords = restored.hosts.filter {
            $0.hasPassword && secrets.hostPasswords[$0.id] == nil && hosts[$0.id]?.hasPassword != true
        }
        let missingSaved = restored.savedPasswords.filter {
            $0.hasSecret && secrets.savedPasswords[$0.id] == nil && saved[$0.id]?.hasSecret != true
        }
        return missingKeys.map { BackupRecord(kind: .key, id: $0.id, name: $0.name) }
            + missingPasswords.map { BackupRecord(kind: .host, id: $0.id, name: $0.label) }
            + missingSaved.map { BackupRecord(kind: .savedPassword, id: $0.id, name: $0.name) }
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
        folders.map { BackupRecord(kind: .folder, id: $0.id, name: $0.name, folderSymbol: $0.symbol) }
            + hosts.map { BackupRecord(kind: .host, id: $0.id, name: $0.label) }
            + keys.map { BackupRecord(kind: .key, id: $0.id, name: $0.name) }
            + savedPasswords.map { BackupRecord(kind: .savedPassword, id: $0.id, name: $0.name) }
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
            keys: keys.sorted { $0.id.uuidString < $1.id.uuidString },
            savedPasswords: savedPasswords.sorted { $0.id.uuidString < $1.id.uuidString },
            forwards: forwards.sorted { $0.id.uuidString < $1.id.uuidString },
            routes: routes.sorted { $0.id.uuidString < $1.id.uuidString }
        )
    }

    func selected(for mode: BackupApplyMode, current: LibraryArchive) -> LibraryArchive {
        guard mode == .addMissing else { return self }
        return LibraryArchive(
            folders: missing(folders, from: current.folders),
            hosts: missing(hosts, from: current.hosts),
            keys: missing(keys, from: current.keys),
            savedPasswords: missing(savedPasswords, from: current.savedPasswords),
            forwards: missing(forwards, from: current.forwards),
            routes: missing(routes, from: current.routes)
        )
    }

    private func missing<T: Identifiable>(_ incoming: [T], from current: [T]) -> [T] {
        let ids = Set(current.map(\.id))
        return incoming.filter { !ids.contains($0.id) }
    }
}
