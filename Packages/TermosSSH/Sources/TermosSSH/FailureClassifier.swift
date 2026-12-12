import Foundation

enum SSHFailureClassifier {
    static func isLocalFailure(stderr: String) -> Bool {
        localFailurePatterns.contains { stderr.contains($0) }
    }

    private static let localFailurePatterns = [
        "Could not open a connection to your authentication agent",
        "Agent admitted failure to sign",
        "agent failed",
        "signing failed",
        "no such identity",
        "key_load_public: No such file or directory",
        "cannot read private key",
    ]

    static func classify(
        exitCode: Int32,
        stderr: String,
        endpoint: SSHEndpoint
    ) -> SSHError? {
        guard exitCode != 0 else { return nil }
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("Too many authentication failures")
            || text.contains("Permission denied")
        {
            return .authenticationFailed(endpoint: endpoint)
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
        if text.contains("Could not resolve hostname") {
            return .dnsFailure(host: dnsHost(from: text) ?? endpoint.host)
        }
        if text.contains("Control socket connect") {
            return .connectionLost
        }
        if text.contains("Connection refused") {
            return .connectionRefused(endpoint: endpoint)
        }
        if text.contains("timed out") {
            return .timedOut(endpoint: endpoint)
        }
        if text.contains("Connection closed") || text.contains("Connection reset")
            || text.contains("Broken pipe")
        {
            return .connectionLost
        }
        return .unknown(text: String(text.prefix(4000)))
    }

    private static func dnsHost(from text: String) -> String? {
        guard
            let match = dnsPattern.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text))
        else {
            return nil
        }
        let range = match.range(at: 1)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static let hostKeyUnknownPattern = try! NSRegularExpression(
        pattern: "host key is known for"
    )
    private static let dnsPattern = try! NSRegularExpression(
        pattern: "Could not resolve hostname (\\S+?):"
    )
}
