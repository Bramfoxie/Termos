import Foundation
import TermosSSH

/// Finds a short OS name such as "Ubuntu 24.04.1 LTS" over an existing connection.
enum OSDetection {
    /// POSIX sh, so it runs under any login shell through `sh -c`.
    static let script = """
        if [ -r /etc/os-release ]; then . /etc/os-release; echo "${PRETTY_NAME:-$NAME $VERSION_ID}"; \
        elif command -v sw_vers >/dev/null 2>&1; then echo "macOS $(sw_vers -productVersion)"; \
        else uname -sr; fi
        """

    static func detect(on connection: any SSHConnection) async -> String? {
        let command = "sh -c " + SSHRemoteCommand.quote(script)
        guard let result = try? await connection.exec(command, stdin: nil, timeout: 10),
            result.exitStatus == 0
        else { return nil }
        return parse(result.stdoutText)
    }

    static func parse(_ output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let clean = String(line.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
            .trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return nil }
        return String(clean.prefix(64))
    }
}
