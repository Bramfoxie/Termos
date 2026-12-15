import Foundation
import TermosCore
import TermosDesign
import TermosStore

/// Hosts, folders, identities, forwards and routes for `--termos-sample-data`, matching the mockup.
/// Seeded into an in-memory store only; the key texts are placeholders, not usable keys.
@MainActor
enum SampleData {
    private struct HostSeed {
        var label: String
        var hostname: String
        var port = 22
        var folder: String?
        var identity: String
        var color: HostColor
        var symbol: HostSymbol
        var os: String
    }

    static func seed(into environment: AppEnvironment) async {
        do {
            try await seedRecords(into: environment)
        } catch {
            AppLog(category: .app).logger.error("Sample data could not be seeded")
        }
    }

    private static func seedRecords(into environment: AppEnvironment) async throws {
        var folderIDs: [String: UUID] = [:]
        let folders: [(String, String, HostColor)] = [
            ("Production", "server.rack", .coral),
            ("Staging", "flask", .violet),
            ("Databases", "cylinder.split.1x2", .teal),
            ("Homelab", "house", .green),
            ("Clients", "briefcase", .amber),
        ]
        for (name, symbol, color) in folders {
            let folder = try await environment.folders.create(NewFolder(
                name: name, symbol: symbol, color: Presentation.tint(for: color), kind: .hosts
            ))
            folderIDs[name] = folder.id
        }
        let monitoring = try await environment.folders.create(NewFolder(
            name: "Monitoring", symbol: "chart.line.uptrend.xyaxis", color: .orange, kind: .forwards
        ))

        var identityIDs: [String: UUID] = [:]
        let key = { (type: String, fingerprint: String) -> SecretInput in
            .privateKey(
                text: "-----BEGIN OPENSSH PRIVATE KEY-----\nsample-\(type)-key\n-----END OPENSSH PRIVATE KEY-----\n",
                keyInfo: ImportedKey(isEncrypted: false, keyType: type, fingerprint: fingerprint)
            )
        }
        let identities: [(String, String, IdentityKind, SecretInput?, String?)] = [
            ("deploy", "deploy", .key, key("ED25519", "SHA256:9vQx3T1mLk0P2wYc8rAe4Zs7uNfH6bJd"), "correct horse"),
            ("ops", "ops", .password, .password("Tq8#vR2!mW4p-Lz"), nil),
            ("admin", "admin", .password, .password("nas-admin-2026"), nil),
            ("root agent", "root", .agent, nil, nil),
            ("ci", "ci", .key, key("ECDSA", "SHA256:Hc2Lw9Qp4Rt7Yx1Ze5Ab8Cd3Ef6Gh0Ij"), nil),
            ("postgres", "postgres", .password, .password("pg-sample-pass"), nil),
            ("core", "core", .agent, nil, nil),
            ("builder", "builder", .key, key("RSA", "SHA256:Lm4Np7Qr0St3Uv6Wx9Yz2Ab5Cd8Ef1Gh"), nil),
        ]
        for (name, username, kind, secret, passphrase) in identities {
            let identity = try await environment.identities.create(NewIdentity(name: name, username: username, kind: kind, secret: secret, passphrase: passphrase))
            identityIDs[name] = identity.id
        }

        let hosts: [HostSeed] = [
            HostSeed(label: "api-eu-1", hostname: "10.0.4.12", folder: "Production", identity: "deploy", color: .coral, symbol: .bolt, os: "Ubuntu 24.04"),
            HostSeed(label: "edge-proxy", hostname: "edge.example.com", folder: "Production", identity: "root agent", color: .amber, symbol: .globe, os: "Alpine 3.20"),
            HostSeed(label: "build-mac", hostname: "mac-mini.local", folder: "Homelab", identity: "builder", color: .indigo, symbol: .mini, os: "macOS 26.1"),
            HostSeed(label: "nas", hostname: "192.168.1.40", folder: "Homelab", identity: "admin", color: .green, symbol: .drive, os: "Debian 12"),
            HostSeed(label: "db-primary", hostname: "10.0.6.20", folder: "Databases", identity: "postgres", color: .teal, symbol: .database, os: "Ubuntu 22.04"),
            HostSeed(label: "staging-web", hostname: "staging.example.com", folder: "Staging", identity: "deploy", color: .violet, symbol: .flask, os: "Ubuntu 24.04"),
            HostSeed(label: "k8s-node-2", hostname: "10.0.5.22", folder: "Production", identity: "core", color: .blue, symbol: .rack, os: "Flatcar 4081"),
            HostSeed(label: "acme-shop", hostname: "shop.example.com", port: 2222, folder: "Clients", identity: "deploy", color: .violet, symbol: .briefcase, os: "Ubuntu 22.04"),
            HostSeed(label: "grafana", hostname: "metrics.example.com", folder: "Production", identity: "ops", color: .orange, symbol: .chart, os: "Debian 12"),
            HostSeed(label: "ci-runner-03", hostname: "10.0.9.11", folder: "Staging", identity: "ci", color: .indigo, symbol: .hammer, os: "Linux 6.8"),
        ]
        var hostIDs: [String: UUID] = [:]
        for seed in hosts {
            let host = try await environment.hosts.create(NewHost(
                label: seed.label,
                hostname: seed.hostname,
                port: seed.port,
                folderID: seed.folder.flatMap { folderIDs[$0] },
                identityID: identityIDs[seed.identity],
                symbol: HostSymbolCoding.encode(seed.symbol),
                tint: Presentation.tint(for: seed.color),
                startupCommand: seed.label == "api-eu-1" ? "tmux new -A -s main" : "",
                aiVisible: ["api-eu-1", "edge-proxy", "staging-web", "ci-runner-03"].contains(seed.label)
            ))
            _ = try await environment.hosts.recordDetectedOS(seed.os, for: host.id)
            hostIDs[seed.label] = host.id
        }
        if let api = hostIDs["api-eu-1"], let edge = hostIDs["edge-proxy"] {
            var edit = HostEdit(try await environment.hosts.get(api))
            edit.jumpHostID = edge
            _ = try await environment.hosts.update(api, edit)
        }
        for label in ["api-eu-1", "edge-proxy", "build-mac", "nas"] {
            if let id = hostIDs[label] { _ = try await environment.hosts.setPinned(true, for: id) }
        }
        let now = Date()
        let connections: [(String, TimeInterval)] = [
            ("k8s-node-2", 4 * 60),
            ("grafana", 2 * 3600),
            ("acme-shop", 26 * 3600),
            ("ci-runner-03", 3 * 24 * 3600),
        ]
        for (label, age) in connections {
            if let id = hostIDs[label] {
                _ = try await environment.hosts.setLastConnectedAt(now.addingTimeInterval(-age), for: id)
            }
        }

        func rule(_ listen: Int, _ host: String?, _ port: Int?, bind: String = "127.0.0.1") -> ForwardRule {
            ForwardRule(bindAddress: bind, listenPort: listen, destinationHost: host, destinationPort: port)
        }
        let forwards: [(String, ForwardKind, String, UUID?, [ForwardRule], Bool, HostColor)] = [
            ("Postgres prod", .local, "api-eu-1", nil, [rule(15432, "10.0.6.20", 5432)], true, .teal),
            ("Grafana", .local, "grafana", monitoring.id, [rule(3000, "metrics.example.com", 3000)], true, .orange),
            ("Webhook relay", .remote, "api-eu-1", nil, [rule(8080, "localhost", 4000)], false, .coral),
            ("SOCKS via edge", .dynamic, "edge-proxy", nil, [rule(1080, nil, nil)], true, .amber),
            ("Kibana", .local, "api-eu-1", monitoring.id, [rule(5601, "10.0.7.4", 5601)], false, .violet),
            ("Redis cache", .local, "db-primary", nil, [rule(6379, "10.0.6.31", 6379), rule(6380, "10.0.6.32", 6379)], false, .blue),
        ]
        for (name, kind, hostLabel, folder, rules, enabled, color) in forwards {
            guard let hostID = hostIDs[hostLabel] else { continue }
            _ = try await environment.forwards.create(NewForward(
                name: name, hostID: hostID, folderID: folder, kind: kind, rules: rules,
                enabled: enabled, tint: Presentation.tint(for: color)
            ))
        }

        // The interfaces match the made-up ones of `--termos-routes-demo`.
        let office = RouteInterfaceIdentity(name: "utun4", kind: "vpn", serviceID: "DEMO-SERVICE-OFFICE", vpnID: "DEMO-VPN-OFFICE", displayName: "Office VPN", networks: ["10.8.0.0/24"])
        let lab = RouteInterfaceIdentity(name: "utun6", kind: "vpn", serviceID: "DEMO-SERVICE-HOME", vpnID: "DEMO-VPN-HOME", displayName: "Home Lab", networks: ["10.66.0.0/16"])
        let travel = RouteInterfaceIdentity(name: "utun9", kind: "vpn", vpnID: "DEMO-VPN-TRAVEL", displayName: "Travel VPN")
        // A tunnel without VPN or service identifiers: the home lab VPN shares its range but has
        // another address, so the rule waits and offers it for confirmation.
        let labTunnel = RouteInterfaceIdentity(name: "utun7", kind: "vpn", displayName: "Lab tunnel", networks: ["10.66.0.0/16"], addresses: ["10.66.0.9"])
        _ = try await environment.routes.create([
            NewNetworkRoute(name: "NAS through the office VPN", destinationKind: .host, hostID: hostIDs["nas"], via: .interface, interface: office),
            NewNetworkRoute(name: "Lab network", destinationKind: .address, address: "192.0.2.0/24", via: .interface, interface: lab),
            NewNetworkRoute(name: "Video calls past the VPN", destinationKind: .address, address: "198.51.100.7/32", via: .direct),
            NewNetworkRoute(destinationKind: .address, address: "172.20.0.0/16", via: .interface, interface: office),
            NewNetworkRoute(destinationKind: .host, hostID: hostIDs["grafana"], via: .interface, interface: travel),
            NewNetworkRoute(name: "Edge proxy through the office VPN", destinationKind: .host, hostID: hostIDs["edge-proxy"], via: .interface, interface: office),
            NewNetworkRoute(name: "Backups through the lab tunnel", destinationKind: .address, address: "10.66.20.0/24", via: .interface, interface: labTunnel),
            NewNetworkRoute(name: "Test bench", enabled: false, destinationKind: .address, address: "203.0.113.5/32", via: .interface, interface: office),
        ])
    }
}
