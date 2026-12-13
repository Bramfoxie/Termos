import Foundation
import TermosCore
import TermosDesign
import TermosStore

/// Records for `--termos-seed-file`, such as hosts that point at local test servers.
///
/// ```json
/// {"folders": [{"name": "Docker", "color": "teal"}],
///  "identities": [{"name": "tester", "username": "tester", "kind": "password", "secret": "pass"}],
///  "hosts": [{"label": "api-eu-1", "hostname": "127.0.0.1", "port": 2201, "identity": "tester",
///             "folder": "Docker", "color": "coral", "symbol": "bolt", "jump": null, "pinned": true}],
///  "forwards": [{"name": "Web", "host": "api-eu-1", "kind": "local", "bind": "127.0.0.1",
///                "listenPort": 18080, "destinationHost": "127.0.0.1", "destinationPort": 80, "enabled": true}]}
/// ```
/// `kind` of an identity is `password` (a secret is required), `key` (`secret` holds the key
/// text, `passphrase` is optional) or `agent`. `symbol` is an SF Symbol name as the store keeps
/// it. A host without an identity takes its user name from `user`. `ai: true` makes a host
/// visible to agents; `aiConfirmation` is `always`, `never` or `default`.
struct SeedFile: Decodable {
    struct Folder: Decodable {
        var name: String
        var color: String?
    }

    struct Identity: Decodable {
        var name: String
        var username: String
        var kind: String
        var secret: String?
        var passphrase: String?
    }

    struct Host: Decodable {
        var label: String
        var hostname: String
        var port: Int?
        var identity: String?
        /// The user name of a host without an identity.
        var user: String?
        var folder: String?
        var color: String?
        var symbol: String?
        var jump: String?
        var pinned: Bool?
        var startupCommand: String?
        var ai: Bool?
        var aiConfirmation: String?
    }

    struct Forward: Decodable {
        var name: String
        var host: String
        var kind: String
        var bind: String?
        var listenPort: Int
        var destinationHost: String?
        var destinationPort: Int?
        var enabled: Bool?
        var color: String?
    }

    var folders: [Folder]?
    var identities: [Identity]?
    var hosts: [Host]?
    var forwards: [Forward]?

    @MainActor
    static func seed(from url: URL, into environment: AppEnvironment) async {
        do {
            let file = try JSONDecoder().decode(SeedFile.self, from: Data(contentsOf: url))
            try await file.seed(into: environment)
        } catch {
            AppLog(category: .app).logger.error("The seed file could not be loaded: \(String(describing: error), privacy: .public)")
        }
    }

    @MainActor
    private func seed(into environment: AppEnvironment) async throws {
        func tint(_ name: String?) -> TintName? { name.flatMap(TintName.init(rawValue:)) }
        var folderIDs: [String: UUID] = [:]
        for folder in folders ?? [] {
            folderIDs[folder.name] = try await environment.folders.create(NewFolder(
                name: folder.name, symbol: Presentation.defaultFolderSymbol, color: tint(folder.color), kind: .hosts)).id
        }
        var identityIDs: [String: UUID] = [:]
        for identity in identities ?? [] {
            let kind: IdentityKind = switch identity.kind {
            case "key": .key
            case "agent": .agent
            default: .password
            }
            var secret: SecretInput?
            switch kind {
            case .password:
                secret = identity.secret.map(SecretInput.password)
            case .key:
                if let text = identity.secret {
                    secret = .privateKey(text: text, keyInfo: try await KeyImport.importKey(Data(text.utf8)))
                }
            case .agent:
                secret = nil
            }
            identityIDs[identity.name] = try await environment.identities.create(NewIdentity(
                name: identity.name, username: identity.username, kind: kind, secret: secret, passphrase: identity.passphrase)).id
        }
        var hostIDs: [String: UUID] = [:]
        for host in hosts ?? [] {
            let created = try await environment.hosts.create(NewHost(
                label: host.label,
                hostname: host.hostname,
                port: host.port ?? StoreValidation.defaultSSHPort,
                folderID: host.folder.flatMap { folderIDs[$0] },
                identityID: host.identity.flatMap { identityIDs[$0] },
                usernameOverride: host.user ?? "",
                symbol: host.symbol,
                tint: tint(host.color),
                startupCommand: host.startupCommand ?? ""))
            hostIDs[host.label] = created.id
            if host.pinned == true { _ = try await environment.hosts.setPinned(true, for: created.id) }
            if host.ai != nil || host.aiConfirmation != nil {
                var edit = HostEdit(created)
                edit.aiVisible = host.ai ?? false
                edit.aiConfirmation = switch host.aiConfirmation {
                case "always": .alwaysConfirm
                case "never": .neverConfirm
                default: .followDefault
                }
                _ = try await environment.hosts.update(created.id, edit)
            }
        }
        for host in hosts ?? [] {
            guard let jump = host.jump, let id = hostIDs[host.label], let jumpID = hostIDs[jump] else { continue }
            var edit = HostEdit(try await environment.hosts.get(id))
            edit.jumpHostID = jumpID
            _ = try await environment.hosts.update(id, edit)
        }
        for forward in forwards ?? [] {
            guard let hostID = hostIDs[forward.host] else { continue }
            let kind: ForwardKind = switch forward.kind {
            case "remote": .remote
            case "dynamic": .dynamic
            default: .local
            }
            do {
                _ = try await environment.forwards.create(NewForward(
                    name: forward.name, hostID: hostID, kind: kind,
                    rules: [ForwardRule(bindAddress: forward.bind ?? "127.0.0.1", listenPort: forward.listenPort,
                                        destinationHost: forward.destinationHost, destinationPort: forward.destinationPort)],
                    enabled: forward.enabled ?? false, tint: tint(forward.color)))
            } catch {
                AppLog(category: .app).logger.error("The seed forward \(forward.name, privacy: .public) was skipped: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
