import Foundation

enum SSHValidationError: Error, Equatable {
    case invalidHost(String)
    case invalidUser(String)
    case invalidPort(Int)
}

enum SSHInputValidation {
    static func validate(_ endpoint: SSHEndpoint) throws(SSHValidationError) {
        try validateHost(endpoint.host)
        try validateUsername(endpoint.username)
        guard (1...65535).contains(endpoint.port) else {
            throw SSHValidationError.invalidPort(endpoint.port)
        }
    }

    static func validateHost(_ host: String) throws(SSHValidationError) {
        guard !host.isEmpty, host.count <= 253, host.first != "-",
            host.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace && !$0.isASCIIControl && $0.value != 0 }),
            !host.contains("%")
        else {
            throw SSHValidationError.invalidHost(host)
        }
        if host.contains(":") {
            guard host.hasPrefix("["), host.hasSuffix("]") else {
                throw SSHValidationError.invalidHost(host)
            }
            let inner = String(host.dropFirst().dropLast())
            var addr = in6_addr()
            guard inet_pton(AF_INET6, inner, &addr) == 1 else {
                throw SSHValidationError.invalidHost(host)
            }
            return
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            return
        }
        guard host.unicodeScalars.allSatisfy({
            $0.isASCIIAlphanumeric || $0 == "." || $0 == "_" || $0 == "-" || $0 == "~"
        }) else {
            throw SSHValidationError.invalidHost(host)
        }
    }

    static func validateUsername(_ user: String) throws(SSHValidationError) {
        guard !user.isEmpty, user.count <= 64, user.first != "-",
            user.unicodeScalars.allSatisfy({
                $0.isASCIIAlphanumeric || $0 == "." || $0 == "_" || $0 == "-" || $0 == "@"
            })
        else {
            throw SSHValidationError.invalidUser(user)
        }
    }

    static func configValue(_ value: String, escapePercent: Bool = false) -> String {
        var text = value
        if escapePercent {
            text = text.replacingOccurrences(of: "%", with: "%%")
        }
        text = text.replacingOccurrences(of: "\\", with: "\\\\")
        text = text.replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(text)\""
    }
}

enum SSHSignalHandling {
    /// Pipes and sockets to short-lived helpers break routinely (a child
    /// that exits while stdin is written, an askpass peer that disconnects
    /// mid-answer). Without this the first such EPIPE would terminate the
    /// app; with it every write reports an error the caller handles.
    static func ignoreSIGPIPE() {
        _ = once
    }

    private static let once: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()
}

enum SSHRuntimeValidation {
    static func prepareSocketDirectory(_ path: String) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw SSHError.unknown(text: "not a directory: \(path)")
            }
        } else {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        var status = stat()
        guard lstat(path, &status) == 0 else {
            throw SSHError.unknown(text: "cannot inspect directory: \(path)")
        }
        guard status.st_mode & S_IFMT == S_IFDIR else {
            throw SSHError.unknown(text: "refusing symlinked directory: \(path)")
        }
        guard status.st_uid == geteuid() else {
            throw SSHError.unknown(text: "directory owned by another user: \(path)")
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: path)
        var verified = stat()
        guard lstat(path, &verified) == 0,
            verified.st_mode & S_IFMT == S_IFDIR,
            verified.st_uid == geteuid(),
            verified.st_mode & 0o777 == 0o700
        else {
            throw SSHError.unknown(text: "cannot secure directory: \(path)")
        }
    }
}

private extension Unicode.Scalar {
    var isASCIIAlphanumeric: Bool {
        switch value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        default: return false
        }
    }

    var isASCIIControl: Bool {
        value < 0x20 || value == 0x7F
    }
}
