import Foundation

enum SSHFailureClassifier {
    static func classify(
        exitCode: Int32,
        stderr: String,
        endpoint: SSHEndpoint
    ) -> SSHError? {
        guard exitCode != 0 else { return nil }
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("Too many authentication failures")
            || text.split(whereSeparator: { $0.isNewline }).last?.hasPrefix(
                "\(endpoint.username)@\(KnownHostsStore.normalized(endpoint.host)): Permission denied (")
                == true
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
            return .dnsFailure(host: endpoint.host)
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
        return .unknown(text: "SSH process failed")
    }

    private static let hostKeyUnknownPattern = try! NSRegularExpression(
        pattern: "host key is known for"
    )
}
