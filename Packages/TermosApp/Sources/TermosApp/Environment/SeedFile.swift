import Foundation
import TermosCore
import TermosDesign
import TermosStore

/// Records for `--termos-seed-file`, such as hosts that point at local test servers.
///
/// ```json
/// {"folders": [{"name": "Docker", "color": "teal"}],
///  "keys": [{"name": "ci", "secret": "-----BEGIN OPENSSH PRIVATE KEY-----...", "passphrase": null}],
///  "hosts": [{"label": "api-eu-1", "hostname": "127.0.0.1", "port": 2201, "user": "tester",
///             "auth": "password", "password": "pass", "folder": "Docker", "color": "coral",
///             "symbol": "bolt", "jump": null, "pinned": true}],
///  "forwards": [{"name": "Web", "host": "api-eu-1", "kind": "local", "bind": "127.0.0.1",
///                "listenPort": 18080, "destinationHost": "127.0.0.1", "destinationPort": 80, "enabled": true}]}
/// ```
/// `auth` of a host is `ask` (the default), `password` (`password` is optional), `key` (`key`
/// names an entry of `keys`) or `agent`. `secret` of a key holds the key text. `symbol` is an SF
/// Symbol name as the store keeps it. `ai: true` makes a host visible to agents; `aiConfirmation`
/// is `always`, `never` or `default`.
struct SeedFile: Decodable {
    struct Folder: Decodable {
        var name: String
        var color: String?
    }

    struct Key: Decodable {
        var name: String
        var secret: String
        var passphrase: String?
    }

    struct Host: Decodable {
        var label: String
        var hostname: String
        var port: Int?
        var user: String?
        var auth: String?
        var password: String?
        var key: String?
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
    var keys: [Key]?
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
        var keyIDs: [String: UUID] = [:]
        for key in keys ?? [] {
            keyIDs[key.name] = try await environment.keys.create(NewKey(
                name: key.name, privateKey: try await .imported(key.secret), passphrase: key.passphrase)).id
        }
        var hostIDs: [String: UUID] = [:]
        for host in hosts ?? [] {
            let method: HostAuthMethod = switch host.auth {
            case "password": .password
            case "key": .key
            case "agent": .agent
            default: .ask
            }
            let created = try await environment.hosts.create(NewHost(
                label: host.label,
                hostname: host.hostname,
                port: host.port ?? StoreValidation.defaultSSHPort,
                folderID: host.folder.flatMap { folderIDs[$0] },
                username: host.user ?? "",
                authMethod: method,
                keyID: host.key.flatMap { keyIDs[$0] },
                password: method == .password ? host.password : nil,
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
