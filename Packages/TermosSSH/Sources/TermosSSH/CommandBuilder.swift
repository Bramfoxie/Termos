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
    /// `knownHosts` and the hosts' agent names are paths relative to the
    /// connection directory.
    static func config(hosts: [SSHHostBlock], knownHosts: String) -> String {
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
            lines.append("  GlobalKnownHostsFile /dev/null")
            lines.append(
                "  StrictHostKeyChecking \(host.strictHostKeys ? "yes" : "ask")")
            lines.append("  UpdateHostKeys no")
            lines.append("  ControlMaster no")
            lines.append("  ControlPath none")
            // The server's MaxAuthTries ends retries first; a declined
            // prompt stops the process.
            lines.append("  NumberOfPasswordPrompts \(host.slave ? 1 : 32)")
            // Slaves stay at ERROR: exec treats any line in its -E log as a
            // failed session. INFO is the level of "Connection closed by".
            lines.append("  LogLevel \(host.slave ? "ERROR" : "INFO")")
            lines.append("  ConnectTimeout 10")
            lines.append("  ServerAliveInterval 15")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Config files and control sockets are names relative to the connection
/// directory, which is the working directory of every ssh process.
enum SSHCommandBuilder {
    static func masterArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-N", "-n", "-o", "ControlMaster=yes",
            "-S", controlSocket, "--", alias,
        ]
    }

    static func checkArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-O", "check", "-S", controlSocket, "--", alias,
        ]
    }

    /// `request` is an `-O` command with its options, such as
    /// `-O forward -L 127.0.0.1:8080:host:80`.
    static func controlArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String, request: [String]
    ) -> [String] {
        [sshPath, "-F", configFile] + request + ["-S", controlSocket, "--", alias]
    }

    static func stopArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-O", "exit", "-S", controlSocket, "--", alias,
        ]
    }

    /// `ssh -O check` reports `Master running (pid=1234)`. Only output naming
    /// our own master counts as readiness; a stale socket handed to another
    /// owner must not satisfy us.
    static func checkOutputMatchesPid(_ text: String, pid: Int32) -> Bool {
        pid > 0 && text.trimmingCharacters(in: .whitespacesAndNewlines) == "Master running (pid=\(pid))"
    }

    /// `log` receives the slave's own diagnostics, which keeps them apart
    /// from the remote command's stderr.
    static func execArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String,
        log: String, command: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-S", controlSocket, "-E", log, "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", "--", alias, command,
        ]
    }

    static func subsystemArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String, name: String
    ) -> [String] {
        [
            sshPath, "-F", configFile, "-S", controlSocket, "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", "-T", "-s", "--", alias, name,
        ]
    }

    /// With `log`, ssh writes its debug output to that file instead of the terminal, where
    /// `ShellEndLog` finds out how the shell ended.
    static func shellArguments(
        sshPath: String, configFile: String, controlSocket: String, alias: String, log: String? = nil
    ) -> [String] {
        var arguments = [
            sshPath, "-F", configFile, "-S", controlSocket, "-o",
            "ControlMaster=no", "-o", "BatchMode=yes", "-tt",
        ]
        if let log { arguments += ["-o", "LogLevel=DEBUG2", "-E", log] }
        return arguments + ["--", alias]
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
