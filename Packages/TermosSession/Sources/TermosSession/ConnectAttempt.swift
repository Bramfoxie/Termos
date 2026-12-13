import Foundation
import TermosSSH

/// One connection attempt for a route. Every session and forward that waits for the route
/// sees the same progress and the same prompt, and any of them may answer it.
@MainActor
final class ConnectAttempt {
    let route: ConnectionRoute
    private(set) var progress: ConnectProgress
    private(set) var prompt: SessionPrompt?
    var onChange: (() -> Void)?

    private var pending: (id: Int, continuation: CheckedContinuation<SSHPromptResponse, Never>, prompt: SessionPrompt)?
    private var nextPromptID = 0
    /// Secrets the user asked to keep, written once the attempt succeeds.
    private(set) var saves: [(identity: UUID, secret: TypedSecret)] = []
    /// Passphrases typed in this attempt, reused when the next credential loads the same
    /// key. `used` holds the credentials that got the value; a credential that asks again
    /// was given a wrong passphrase.
    private var passphrases: [String: (value: String, used: Set<String>)] = [:]
    /// The credential of the pending passphrase prompt, as `hop:index`.
    private var pendingCredential: String?

    init(route: ConnectionRoute) {
        self.route = route
        progress = ConnectProgress(hops: route.hops)
    }

    func noteState(_ state: SSHConnectionState) {
        switch state {
        case .connecting: progress.phase = .connecting
        case .authenticating: progress.phase = .authenticating
        case .authenticatingHop(let hop):
            progress.phase = .authenticating
            if progress.hops.indices.contains(hop.index) { progress.activeHop = hop.index }
        case .connected, .disconnected: return
        }
        onChange?()
    }

    /// Asks the user and waits. The transport cancels the calling task when its prompt
    /// timeout passes; the prompt is then withdrawn and declined.
    func handle(_ raw: SSHPrompt) async -> SSHPromptResponse {
        let prompt = translate(raw)
        let credential: String? = if case .keyPassphrase(_, let hop, let index, _) = raw { "\(hop):\(index)" } else { nil }
        if let key = Self.passphraseKey(prompt), let known = passphrases[key] {
            if let credential, known.used.contains(credential) {
                passphrases[key] = nil
            } else {
                if let credential { passphrases[key]?.used.insert(credential) }
                return .value(known.value)
            }
        }
        nextPromptID += 1
        let id = nextPromptID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .decline)
                    return
                }
                pending?.continuation.resume(returning: .decline)
                pending = (id, continuation, prompt)
                pendingCredential = credential
                self.prompt = prompt
                if let hop = hopIndex(of: prompt) { progress.activeHop = hop }
                onChange?()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.withdraw(id) }
        }
    }

    /// Answers the pending prompt only when it is `shown`, so an answer given to an earlier
    /// question never reaches a later one.
    func answer(_ answer: PromptAnswer, to shown: SessionPrompt) {
        guard let (_, continuation, prompt) = pending, prompt == shown else { return }
        pending = nil
        self.prompt = nil
        let response: SSHPromptResponse
        switch (answer, prompt) {
        case (.trust, .hostKeyUnknown), (.trust, .hostKeyChanged):
            response = .accept
        case (.secret(let value, let save), _) where !prompt.isHostKey:
            response = .value(value)
            record(value, save: save, for: prompt)
        default:
            response = .decline
        }
        onChange?()
        continuation.resume(returning: response)
    }

    /// Declines whatever is pending, used when nobody waits for the attempt any more.
    func cancelPrompt() {
        guard let pending else { return }
        withdraw(pending.id)
    }

    private func withdraw(_ id: Int) {
        guard let current = pending, current.id == id else { return }
        pending = nil
        prompt = nil
        onChange?()
        current.continuation.resume(returning: .decline)
    }

    private func record(_ value: String, save: Bool, for prompt: SessionPrompt) {
        switch prompt {
        case .password(let hop, true, _) where save:
            if let identity = hop.identityID {
                saves.removeAll { $0.identity == identity }
                saves.append((identity, .password(value)))
            }
        case .passphrase(let hop, _, let canSave, _):
            if let key = Self.passphraseKey(prompt) { passphrases[key] = (value, Set([pendingCredential].compactMap { $0 })) }
            if save, canSave, let identity = hop?.identityID {
                saves.removeAll { $0.identity == identity }
                saves.append((identity, .passphrase(value)))
            }
        default:
            break
        }
    }

    /// Identifies the key of a passphrase prompt: by fingerprint, else by description.
    /// A key known by neither is never answered from a passphrase typed for another key.
    private static func passphraseKey(_ prompt: SessionPrompt) -> String? {
        guard case .passphrase(_, let description, _, let fingerprint) = prompt else { return nil }
        if let fingerprint { return "fingerprint:" + fingerprint }
        return description.isEmpty ? nil : "description:" + description
    }

    private func hop(for endpoint: SSHEndpoint) -> RouteHop {
        route.hops.first { $0.endpoint == endpoint }
            ?? route.hops.first { $0.endpoint.host == endpoint.host && $0.endpoint.port == endpoint.port }
            ?? RouteHop(name: endpoint.host, endpoint: endpoint)
    }

    private func hopIndex(of prompt: SessionPrompt) -> Int? {
        let hop: RouteHop?
        switch prompt {
        case .hostKeyUnknown(let value, _, _), .hostKeyChanged(let value, _, _, _), .password(let value, _, _),
            .keyboardInteractive(let value, _, _):
            hop = value
        case .passphrase(let value, _, _, _):
            hop = value
        case .other:
            hop = nil
        }
        guard let hop else { return nil }
        return route.hops.firstIndex(of: hop)
    }

    private func translate(_ prompt: SSHPrompt) -> SessionPrompt {
        switch prompt {
        case .hostKeyUnknown(let endpoint, let keyType, let fingerprint):
            return .hostKeyUnknown(hop: hop(for: endpoint), keyType: keyType, fingerprint: fingerprint)
        case .hostKeyChanged(let endpoint, let keyType, let old, let new):
            return .hostKeyChanged(hop: hop(for: endpoint), keyType: keyType, oldFingerprint: old, newFingerprint: new)
        case .password(let endpoint):
            let hop = hop(for: endpoint)
            return .password(hop: hop, canSave: hop.identityKind == .password && hop.identityID != nil)
        case .passphrase(let description):
            // OpenSSH loads keys hop by hop, so the passphrase belongs to the first hop
            // that uses a key and has not finished authentication.
            let start = progress.activeHop ?? 0
            let hop = route.hops[min(start, route.hops.count - 1)...].first { $0.identityKind == .key }
            return .passphrase(hop: hop, keyDescription: description, canSave: hop?.identityID != nil)
        case .passwordAttempt(let endpoint, let index, let attempt):
            let hop = route.hops.indices.contains(index) ? route.hops[index] : hop(for: endpoint)
            return .password(hop: hop, canSave: hop.identityKind == .password && hop.identityID != nil, attempt: attempt)
        case .keyPassphrase(let endpoint, let index, _, let fingerprint):
            let hop = route.hops.indices.contains(index) ? route.hops[index] : hop(for: endpoint)
            return .passphrase(hop: hop, keyDescription: "", canSave: hop.identityID != nil, fingerprint: fingerprint)
        case .keyboardInteractive(let endpoint, let index, let challenge, let text):
            let hop = route.hops.indices.contains(index) ? route.hops[index] : hop(for: endpoint)
            return .keyboardInteractive(hop: hop, challenge: challenge, text: text)
        case .unknown(let text):
            return .other(text: text)
        }
    }
}
