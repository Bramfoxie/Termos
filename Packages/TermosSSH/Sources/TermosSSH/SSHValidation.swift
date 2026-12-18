import Foundation

enum SSHValidationError: Error, Equatable {
    case invalidHost(String)
    case invalidUser(String)
    case invalidPort(Int)

    var sshError: SSHError {
        switch self {
        case .invalidHost: .invalidHost
        case .invalidUser: .invalidUsername
        case .invalidPort: .invalidPort
        }
    }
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
            host.unicodeScalars.allSatisfy({
                !$0.properties.isWhitespace && !$0.isASCIIControl && $0.value != 0
            }),
            !host.contains("%")
        else {
            throw SSHValidationError.invalidHost(host)
        }
        if host.contains(":") {
            let inner = KnownHostsStore.normalized(host)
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
        guard
            host.unicodeScalars.allSatisfy({
                $0.isASCIIAlphanumeric || $0 == "." || $0 == "_" || $0 == "-" || $0 == "~"
            })
        else {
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

enum SSHRuntimeValidation {
    static func isPrivate(_ path: String) -> Bool {
        var info = stat()
        let name = String(path.reversed().drop(while: { $0 == "/" }).reversed())
        return !name.hasSuffix("/.") && !name.hasSuffix("/..") && lstat(name, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o700
    }

    static func prepareSocketDirectory(_ path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.contains(where: { $0.isNewline }),
            mkdir(path, 0o700) == 0 || errno == EEXIST, isPrivate(path)
        else {
            throw SSHError.unknown(text: "Unsafe SSH directory")
        }
    }
}

extension Unicode.Scalar {
    fileprivate var isASCIIAlphanumeric: Bool {
        switch value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        default: return false
        }
    }

    fileprivate var isASCIIControl: Bool {
        value < 0x20 || value == 0x7F
    }
}
