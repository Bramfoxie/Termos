import Foundation

enum PromptPhase: Sendable {
    case addKey(String?)
    case password(SSHEndpoint, String?)
    case interactive(SSHEndpoint)

    func answer(_ text: String, handler: SSHPromptHandler) async -> String? {
        let prompt: SSHPrompt
        switch self {
        case .addKey(let passphrase):
            guard text == "Enter passphrase for (stdin): " else { return nil }
            if let passphrase { return passphrase }
            prompt = .passphrase(keyDescription: "Private key")
        case .password(let endpoint, let secret):
            let host = KnownHostsStore.normalized(endpoint.host)
            guard text == "\(endpoint.username)@\(host)'s password: " else { return nil }
            if let secret { return secret }
            prompt = .password(endpoint: endpoint)
        case .interactive(let endpoint):
            guard !text.isEmpty else { return nil }
            prompt = .keyboardInteractive(endpoint: endpoint, text: text, echo: false)
        }
        guard case .value(let reply) = await handler(prompt), !Task.isCancelled else { return nil }
        return reply
    }
}
