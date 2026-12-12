import Foundation

struct SSHHostBlock: Sendable {
    var alias: String
    var hostName: String
    var port: Int
    var user: String
    var identityAgent: String?
    var identitiesOnly: Bool
    var preferredAuthentications: String?
    var proxyJump: String?
    var batchMode: Bool
}

enum SSHConfigBuilder {
    static func config(
        hosts: [SSHHostBlock],
        knownHosts: String,
        globalKnownHosts: String
    ) -> String {
        var lines: [String] = []
        for host in hosts {
            lines.append("Host \(host.alias)")
            lines.append("  HostName \(host.hostName)")
            lines.append("  Port \(host.port)")
            lines.append("  User \(host.user)")
            if let agent = host.identityAgent {
                lines.append("  IdentityAgent \(agent)")
            }
            lines.append("  IdentitiesOnly \(host.identitiesOnly ? "yes" : "no")")
            if let methods = host.preferredAuthentications {
                lines.append("  PreferredAuthentications \(methods)")
            }
            if let jump = host.proxyJump {
                lines.append("  ProxyJump \(jump)")
            }
            if host.batchMode {
                lines.append("  BatchMode yes")
            }
            lines.append("  UserKnownHostsFile \(knownHosts)")
            lines.append("  GlobalKnownHostsFile \(globalKnownHosts)")
            lines.append("  StrictHostKeyChecking ask")
            lines.append("  ControlMaster no")
            lines.append("  ControlPath none")
            lines.append("  NumberOfPasswordPrompts 1")
            lines.append("  ConnectTimeout 10")
            lines.append("  ServerAliveInterval 15")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

enum SSHCommandBuilder {
    static func masterArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-N", "-n", "-o", "ControlMaster=yes", "-o",
            "ControlPath=\(controlSocket)", alias,
        ]
    }

    static func checkArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-O", "check", "-o", "ControlPath=\(controlSocket)",
            alias,
        ]
    }

    static func stopArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-O", "exit", "-o", "ControlPath=\(controlSocket)",
            alias,
        ]
    }

    static func execArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String,
        command: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-o", "ControlPath=\(controlSocket)", "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", alias, command,
        ]
    }

    static func shellArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-o", "ControlPath=\(controlSocket)", "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", "-tt", alias,
        ]
    }

    static func baseEnvironment(home: String, sshDirectory: String) -> [String: String] {
        [
            "PATH": "\(sshDirectory):/usr/bin:/bin",
            "LC_ALL": "C",
            "LANG": "C",
            "HOME": home,
            "SSH_AUTH_SOCK": "",
        ]
    }

    static func askpassEnvironment(
        base: [String: String], askpassPath: String, socketPath: String
    ) -> [String: String] {
        var env = base
        env["SSH_ASKPASS"] = askpassPath
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["TERMOS_ASKPASS_SOCK"] = socketPath
        return env
    }
}
