import CryptoKit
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

/// Counts password prompts of one ssh process and records when an answer
/// was withheld. ssh asks again after every rejected or empty answer, so a
/// withheld answer must end the process instead of sending empty ones.
final class AnswerState: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let earlier: Int
    private var withheld = false

    /// `startingAt` counts password answers an earlier credential of the
    /// same hop already spent, so a rejection is not reported as attempt 1.
    init(startingAt: Int = 0) { earlier = startingAt }

    /// `prompt` numbers the questions of this process, `attempt` those of the hop.
    func next() -> (prompt: Int, attempt: Int) {
        lock.withLock {
            count += 1
            return (count, earlier + count)
        }
    }
    func withhold() { lock.withLock { withheld = true } }
    var gaveUp: Bool { lock.withLock { withheld } }
}

/// Identifies a private key credential in prompts.
struct KeyPrompt: Sendable {
    let endpoint: SSHEndpoint
    let hop: Int
    let credential: Int
    let fingerprint: String?
}

/// Answers askpass prompts for one phase. A configured secret is returned
/// without calling the handler, so a handler that never returns holds no
/// secret of ours.
enum PromptPhase: Sendable {
    case addKey(String?, KeyLoadState, KeyPrompt)
    /// `askAfterSecret` lets the handler answer once the configured secret
    /// was rejected; otherwise the attempt gives up and the next credential
    /// is tried.
    case password(SSHEndpoint, hop: Int, String?, askAfterSecret: Bool, AnswerState)
    case interactive(SSHEndpoint, hop: Int, ChallengeCounter, AnswerState)

    var answers: AnswerState? {
        switch self {
        case .addKey: nil
        case .password(_, _, _, _, let state), .interactive(_, _, _, let state): state
        }
    }

    func answer(_ text: String, handler: SSHPromptHandler) async -> String? {
        // ssh may ask again before the master loop has stopped it.
        if answers?.gaveUp == true { return nil }
        let prompt: SSHPrompt
        switch self {
        case .addKey(let passphrase, let state, let key):
            guard text == "Enter passphrase for (stdin): " else { return nil }
            if let passphrase {
                state.record(answered: true)
                return passphrase
            }
            let reply = await reply(
                to: .keyPassphrase(
                    endpoint: key.endpoint, hop: key.hop, credential: key.credential,
                    fingerprint: key.fingerprint),
                handler: handler)
            state.record(answered: reply != nil)
            return reply
        case .password(let endpoint, let hop, let secret, let askAfterSecret, let state):
            let host = KnownHostsStore.normalized(endpoint.host)
            guard text == "\(endpoint.username)@\(host)'s password: " else {
                state.withhold()
                return nil
            }
            let (number, attempt) = state.next()
            if let secret {
                if number == 1 { return secret }
                guard askAfterSecret else {
                    state.withhold()
                    return nil
                }
            }
            prompt = .passwordAttempt(endpoint: endpoint, hop: hop, attempt: attempt)
        case .interactive(let endpoint, let hop, let counter, _):
            guard !text.isEmpty else {
                answers?.withhold()
                return nil
            }
            prompt = .keyboardInteractive(endpoint: endpoint, hop: hop, challenge: counter.next(), text: text)
        }
        let value = await reply(to: prompt, handler: handler)
        if value == nil { answers?.withhold() }
        return value
    }

    private func reply(to prompt: SSHPrompt, handler: SSHPromptHandler) async -> String? {
        guard case .value(let reply) = await handler(prompt), !Task.isCancelled else { return nil }
        return reply
    }
}

enum KeyFingerprint {
    /// The SHA256 fingerprint of an OpenSSH format private key, read from
    /// its public half, which is stored unencrypted. Nil for other formats.
    static func of(pem: String) -> String? {
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let end = "-----END OPENSSH PRIVATE KEY-----"
        guard let start = pem.range(of: begin), let stop = pem.range(of: end, range: start.upperBound..<pem.endIndex),
            let data = Data(base64Encoded: String(pem[start.upperBound..<stop.lowerBound]),
                options: .ignoreUnknownCharacters)
        else { return nil }
        let magic = Data("openssh-key-v1\0".utf8)
        guard data.starts(with: magic) else { return nil }
        var offset = data.startIndex + magic.count
        func string() -> Data? {
            guard data.endIndex - offset >= 4 else { return nil }
            let length = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard length >= 0, data.endIndex - offset >= length else { return nil }
            defer { offset += length }
            return data[offset..<offset + length]
        }
        // OpenSSH PROTOCOL.key: cipher name, KDF name and KDF options precede the key count.
        guard string() != nil, string() != nil, string() != nil, data.endIndex - offset >= 4 else { return nil }
        let count = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        guard count == 1, let blob = string(), !blob.isEmpty else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}
