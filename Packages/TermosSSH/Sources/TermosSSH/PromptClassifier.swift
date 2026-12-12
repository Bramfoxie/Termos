import Foundation

/// Records what happened during one ssh-add run, so a failure can be told
/// apart from a refusal by the server.
final class KeyLoadState: @unchecked Sendable {
    private let lock = NSLock()
    private var answered = false
    private var declined = false

    func record(answered value: Bool) {
        lock.withLock {
            if value { answered = true } else { declined = true }
        }
    }

    var outcome: (answered: Bool, declined: Bool) { lock.withLock { (answered, declined) } }
}

/// Numbers keyboard-interactive challenges within one authentication attempt.
final class ChallengeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int { lock.withLock { count += 1; return count } }
}

/// Answers askpass prompts for one phase. A configured secret is returned
/// without calling the handler, so a handler that never returns holds no
/// secret of ours.
enum PromptPhase: Sendable {
    case addKey(String?, KeyLoadState)
    case password(SSHEndpoint, String?)
    case interactive(SSHEndpoint, hop: Int, ChallengeCounter)

    func answer(_ text: String, handler: SSHPromptHandler) async -> String? {
        let prompt: SSHPrompt
        switch self {
        case .addKey(let passphrase, let state):
            guard text == "Enter passphrase for (stdin): " else { return nil }
            if let passphrase {
                state.record(answered: true)
                return passphrase
            }
            let reply = await reply(to: .passphrase(keyDescription: "Private key"), handler: handler)
            state.record(answered: reply != nil)
            return reply
        case .password(let endpoint, let secret):
            let host = KnownHostsStore.normalized(endpoint.host)
            guard text == "\(endpoint.username)@\(host)'s password: " else { return nil }
            if let secret { return secret }
            prompt = .password(endpoint: endpoint)
        case .interactive(let endpoint, let hop, let counter):
            guard !text.isEmpty else { return nil }
            prompt = .keyboardInteractive(endpoint: endpoint, hop: hop, challenge: counter.next(), text: text)
        }
        return await reply(to: prompt, handler: handler)
    }

    private func reply(to prompt: SSHPrompt, handler: SSHPromptHandler) async -> String? {
        guard case .value(let reply) = await handler(prompt), !Task.isCancelled else { return nil }
        return reply
    }
}
