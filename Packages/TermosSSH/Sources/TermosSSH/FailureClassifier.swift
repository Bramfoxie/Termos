import Foundation

/// Maps the stderr of a failed ssh run during connect to a typed failure.
/// Master and discovery runs log at INFO, so a connection the server closes
/// is reported; OpenSSH logs that at INFO only.
enum SSHFailureClassifier {
    /// `jump` is the previous hop when the run went through a ProxyCommand.
    /// `methods` are the authentication methods the run tried.
    static func classify(
        exitCode: Int32,
        stderr: String,
        endpoint: SSHEndpoint,
        jump: SSHEndpoint? = nil,
        methods: [String] = []
    ) -> SSHError? {
        guard exitCode != 0 else { return nil }
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.split(whereSeparator: { $0.isNewline }).map(String.init)
        let target = "\(endpoint.username)@\(KnownHostsStore.normalized(endpoint.host))"
        if exitCode == 255, let offered = deniedMethods(lines.last, target: target) {
            if !methods.isEmpty, !methods.contains(where: offered.contains) {
                return .authenticationMethodsUnsupported(endpoint: endpoint, offered: offered)
            }
            return .authenticationFailed(endpoint: endpoint)
        }
        if exitCode == 255,
            lines.suffix(3).contains(where: {
                $0.hasPrefix("Received disconnect from ") && $0.hasSuffix(":2: Too many authentication failures")
            })
        {
            return .tooManyAuthenticationFailures(endpoint: endpoint)
        }
        if text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
            || text.contains("has changed and you have requested strict checking")
        {
            return .hostKeyChanged(endpoint: endpoint)
        }
        if text.contains("Host key verification failed")
            || hostKeyUnknownPattern.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)) != nil
        {
            return .hostKeyRejected(endpoint: endpoint)
        }
        if text.contains("Control socket connect") {
            return .connectionLost
        }
        if let jump,
            lines.contains(where: {
                $0.hasPrefix("Stdio forwarding request failed") || $0.hasPrefix("stdio forwarding failed")
                    || channelOpenFailed.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
            })
        {
            return .proxyFailed(jump: jump, target: endpoint)
        }
        if text.contains("Could not resolve hostname") {
            return .dnsFailure(host: endpoint.host)
        }
        if text.contains("Connection refused") {
            return .connectionRefused(endpoint: endpoint)
        }
        if ["Network is unreachable", "No route to host", "Host is down"].contains(where: text.contains) {
            return .networkUnreachable(endpoint: endpoint)
        }
        if text.contains("timed out") {
            return .timedOut(endpoint: endpoint)
        }
        if lines.contains(where: { line in
            line.hasPrefix("kex_exchange_identification: ")
                || ["Connection closed by ", "Connection reset by "].contains(where: line.hasPrefix)
                || line.hasSuffix("Broken pipe") || line.hasSuffix("Connection reset by peer")
        }) {
            return .connectionClosed(endpoint: endpoint)
        }
        return .unknown(text: "SSH process failed")
    }

    /// The methods in `user@host: Permission denied (a,b).`, the last line
    /// ssh prints when the server refused every method it tried.
    private static func deniedMethods(_ line: String?, target: String) -> [String]? {
        let prefix = target + ": Permission denied ("
        guard let line, line.hasPrefix(prefix), line.hasSuffix(").") else { return nil }
        let list = line.dropFirst(prefix.count).dropLast(2)
        return list.split(separator: ",").map(String.init)
    }

    private static let hostKeyUnknownPattern = try! NSRegularExpression(
        pattern: "host key is known for"
    )

    private static let channelOpenFailed = try! NSRegularExpression(
        pattern: "^channel [0-9]+: open failed: "
    )
}
