import Foundation
import Observation
import TermosStore

/// Copies secrets to the pasteboard and clears them again after `clearDelay`, unless
/// something else was copied in between.
@MainActor
@Observable
public final class ClipboardGuard {
    public static let clearDelay: Duration = .seconds(90)

    public private(set) var pendingClear = false

    @ObservationIgnored private let pasteboard: any Pasteboard
    @ObservationIgnored private let sleeper: any Sleeper
    @ObservationIgnored private var generation = 0

    public init(pasteboard: any Pasteboard, sleeper: any Sleeper) {
        self.pasteboard = pasteboard
        self.sleeper = sleeper
    }

    public func copy(_ secret: String) {
        pasteboard.write(secret)
        generation += 1
        let token = generation
        let writtenCount = pasteboard.changeCount
        pendingClear = true
        Task {
            try? await sleeper.sleep(for: Self.clearDelay)
            guard token == generation else { return }
            if pasteboard.changeCount == writtenCount {
                pasteboard.clear()
            }
            pendingClear = false
        }
    }
}

/// Shows saved passwords, passphrases and private keys after the device owner confirms,
/// and hides them again after `revealDuration`.
@MainActor
@Observable
public final class SecretRevealModel {
    public enum Secret: Hashable, Sendable, CaseIterable {
        case password
        case privateKey
        case passphrase
    }

    public enum Failure: Equatable, Sendable {
        case authenticationUnavailable
        case authenticationFailed
        case missing
        /// The system did not allow the read, or the prompt was cancelled. The secret is still saved.
        case accessDenied
        case storeUnavailable
        case readFailed
    }

    public enum State: Equatable, Sendable {
        case hidden
        case authenticating
        case revealed(String)
        case failed(Failure)
    }

    public static let revealDuration: Duration = .seconds(30)

    public private(set) var states: [Secret: State] = [:]
    /// The secret copied last, while its clipboard entry is still pending.
    public private(set) var lastCopied: Secret?

    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private let clipboard: ClipboardGuard
    @ObservationIgnored private var generations: [Secret: Int] = [:]
    public let identityID: UUID

    public init(identity: UUID, environment: AppEnvironment) {
        identityID = identity
        self.environment = environment
        clipboard = environment.clipboard
    }

    public func state(_ secret: Secret) -> State { states[secret] ?? .hidden }

    public func isRevealed(_ secret: Secret) -> Bool {
        if case .revealed = state(secret) { return true }
        return false
    }

    public func revealedValue(_ secret: Secret) -> String? {
        if case .revealed(let value) = state(secret) { return value }
        return nil
    }

    /// Hides a shown secret, or asks for authentication and shows it.
    public func toggle(_ secret: Secret, reason: String) async {
        if isRevealed(secret) {
            hide(secret)
        } else {
            await reveal(secret, reason: reason)
        }
    }

    public func reveal(_ secret: Secret, reason: String) async {
        guard let value = await authenticatedValue(secret, reason: reason) else { return }
        states[secret] = .revealed(value)
        let token = bump(secret)
        try? await environment.sleeper.sleep(for: Self.revealDuration)
        if generations[secret] == token, isRevealed(secret) {
            states[secret] = .hidden
        }
    }

    public func hide(_ secret: Secret) {
        bump(secret)
        states[secret] = .hidden
    }

    public func hideAll() {
        for secret in Secret.allCases { hide(secret) }
    }

    /// Copies the secret, authenticating first unless it is shown.
    public func copy(_ secret: Secret, reason: String) async {
        let value: String
        if let shown = revealedValue(secret) {
            value = shown
        } else {
            guard let loaded = await authenticatedValue(secret, reason: reason) else { return }
            states[secret] = .hidden
            value = loaded
        }
        clipboard.copy(value)
        lastCopied = secret
    }

    private func authenticatedValue(_ secret: Secret, reason: String) async -> String? {
        let previous = state(secret)
        states[secret] = .authenticating
        do {
            try await environment.authenticator.authenticate(reason: reason)
        } catch .cancelled {
            states[secret] = previous == .authenticating ? .hidden : previous
            return nil
        } catch .unavailable {
            states[secret] = .failed(.authenticationUnavailable)
            return nil
        } catch {
            states[secret] = .failed(.authenticationFailed)
            return nil
        }
        do {
            let loaded: String?
            switch secret {
            case .password: loaded = try await environment.identities.password(for: identityID)
            case .privateKey: loaded = try await environment.identities.privateKey(for: identityID)
            case .passphrase: loaded = try await environment.identities.passphrase(for: identityID)
            }
            guard let loaded else {
                states[secret] = .failed(.missing)
                return nil
            }
            return loaded
        } catch StoreError.secretMissing {
            states[secret] = .failed(.missing)
        } catch StoreError.secretAccessDenied {
            states[secret] = .failed(.accessDenied)
        } catch StoreError.secretStoreUnavailable {
            states[secret] = .failed(.storeUnavailable)
        } catch {
            states[secret] = .failed(.readFailed)
        }
        return nil
    }

    @discardableResult
    private func bump(_ secret: Secret) -> Int {
        let next = (generations[secret] ?? 0) + 1
        generations[secret] = next
        return next
    }
}
