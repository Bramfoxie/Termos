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
    var strictHostKeys: Bool = false
    var slave: Bool = false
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
            lines.append("  HostName \(SSHInputValidation.configValue(host.hostName))")
            lines.append("  Port \(host.port)")
            lines.append("  User \(SSHInputValidation.configValue(host.user))")
            if host.slave {
                lines.append("  ProxyCommand /usr/bin/false")
                lines.append("  IdentityFile none")
                lines.append("  IdentitiesOnly yes")
                lines.append("  BatchMode yes")
                lines.append("  PasswordAuthentication no")
                lines.append("  KbdInteractiveAuthentication no")
                lines.append("  PubkeyAuthentication no")
                lines.append("  GSSAPIAuthentication no")
                lines.append("  HostbasedAuthentication no")
            } else {
                if let agent = host.identityAgent {
                    lines.append(
                        "  IdentityAgent \(SSHInputValidation.configValue(agent, escapePercent: true))")
                }
                lines.append("  IdentityFile none")
                lines.append("  IdentitiesOnly \(host.identitiesOnly ? "yes" : "no")")
                if let methods = host.preferredAuthentications {
                    lines.append("  PreferredAuthentications \(methods)")
                }
            }
            if let jump = host.proxyJump, !host.slave {
                lines.append("  ProxyJump \(SSHInputValidation.configValue(jump))")
            }
            lines.append(
                "  UserKnownHostsFile \(SSHInputValidation.configValue(knownHosts, escapePercent: true))"
            )
            lines.append("  GlobalKnownHostsFile \(SSHInputValidation.configValue(globalKnownHosts))")
            lines.append(
                "  StrictHostKeyChecking \(host.strictHostKeys ? "yes" : "ask")")
            lines.append("  UpdateHostKeys no")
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
            "ControlPath=\(SSHInputValidation.configValue(controlSocket, escapePercent: true))", "--", alias,
        ]
    }

    static func checkArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-O", "check", "-o", "ControlPath=\(SSHInputValidation.configValue(controlSocket, escapePercent: true))",
            "--", alias,
        ]
    }

    static func stopArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-O", "exit", "-o", "ControlPath=\(SSHInputValidation.configValue(controlSocket, escapePercent: true))",
            "--", alias,
        ]
    }

    /// `ssh -O check` reports `Master running (pid=1234)`. Only output naming
    /// our own master counts as readiness; a stale socket handed to another
    /// owner must not satisfy us.
    static func checkOutputMatchesPid(_ text: String, pid: Int32) -> Bool {
        pid > 0 && text.trimmingCharacters(in: .whitespacesAndNewlines) == "Master running (pid=\(pid))"
    }

    static func execArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String,
        command: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-o", "ControlPath=\(SSHInputValidation.configValue(controlSocket, escapePercent: true))", "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", "--", alias, command,
        ]
    }

    static func shellArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-o", "ControlPath=\(SSHInputValidation.configValue(controlSocket, escapePercent: true))", "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", "-tt", "--", alias,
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
