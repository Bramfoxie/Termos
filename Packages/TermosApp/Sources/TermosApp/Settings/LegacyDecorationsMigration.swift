import Foundation
import TermosCore
import TermosStore

/// Moves the record attributes that the first app stage kept in the preferences into the store.
///
/// The stage stored host symbols, pins, agent command policies and folder colors under one
/// preferences key, because the store had no fields for them. A value is written only to a field
/// that is still empty. The key is removed once every value is stored or dropped. When the store
/// cannot be written, the key stays and the next launch tries again.
enum LegacyDecorationsMigration {
    static let key = "termos.records.decorations"

    /// The JSON the first stage wrote. Dictionaries keyed by a UUID are encoded as a flat array
    /// of alternating keys and values.
    private struct Payload: Decodable {
        var hostSymbols: [UUID: String]
        var pinnedHosts: [UUID]
        var hostAIPolicies: [UUID: String]
        var folderColors: [UUID: String]

        enum CodingKeys: String, CodingKey {
            case hostSymbols, pinnedHosts, hostAIPolicies, folderColors
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hostSymbols = try container.decodeIfPresent([UUID: String].self, forKey: .hostSymbols) ?? [:]
            pinnedHosts = try container.decodeIfPresent([UUID].self, forKey: .pinnedHosts) ?? []
            hostAIPolicies = try container.decodeIfPresent([UUID: String].self, forKey: .hostAIPolicies) ?? [:]
            folderColors = try container.decodeIfPresent([UUID: String].self, forKey: .folderColors) ?? [:]
        }
    }

    @MainActor
    static func run(defaults: UserDefaults, hosts: any HostRepository, folders: any FolderRepository) async {
        guard let data = defaults.data(forKey: key) else { return }
        let log = AppLog(category: .app).logger
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            log.error("Legacy record attributes are unreadable and were dropped")
            defaults.removeObject(forKey: key)
            return
        }
        do {
            try await migrate(payload, hosts: hosts, folders: folders)
            defaults.removeObject(forKey: key)
        } catch {
            log.error("Legacy record attributes could not be stored and stay in the preferences")
        }
    }

    private static func migrate(_ payload: Payload, hosts: any HostRepository, folders: any FolderRepository) async throws {
        let storedHosts = try await hosts.list(folderID: nil)
        for host in storedHosts {
            var edit = HostEdit(host)
            var changed = false
            if host.symbol == nil, let symbol = payload.hostSymbols[host.id], (try? StoreValidation.symbol(symbol)) != nil {
                edit.symbol = symbol
                changed = true
            }
            if host.aiConfirmation == .followDefault, let policy = payload.hostAIPolicies[host.id].flatMap(confirmation) {
                edit.aiConfirmation = policy
                changed = true
            }
            if changed { _ = try await hosts.update(host.id, edit) }
        }
        let stored = Set(storedHosts.filter { !$0.isPinned }.map(\.id))
        for id in payload.pinnedHosts where stored.contains(id) {
            _ = try await hosts.setPinned(true, for: id)
        }
        for folder in try await folders.list(kind: nil) where folder.color == nil {
            guard let color = payload.folderColors[folder.id].flatMap(TintName.init(rawValue:)) else { continue }
            _ = try await folders.update(folder.id, FolderEdit(name: folder.name, symbol: folder.symbol, color: color))
        }
    }

    private static func confirmation(_ policy: String) -> HostCommandConfirmation? {
        switch policy {
        case "confirmEach": .alwaysConfirm
        case "autoRun": .neverConfirm
        default: nil
        }
    }
}
