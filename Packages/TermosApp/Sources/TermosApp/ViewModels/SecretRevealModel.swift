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

/// One value that is shown or copied only after the device owner confirms, and
/// hides again after `revealDuration`. Load failures are mapped by the caller.
@MainActor
@Observable
final class AuthenticatedReveal {
    enum Failure: Equatable, Sendable {
        case authenticationUnavailable
        case authenticationFailed
        case missing
        case accessDenied
        case storeUnavailable
        case readFailed
    }

    enum State: Equatable, Sendable {
        case hidden
        case authenticating
        case revealed(String)
        case failed(Failure)
    }

    static let revealDuration: Duration = .seconds(30)

    private(set) var state: State = .hidden

    @ObservationIgnored private let authenticator: any OwnerAuthenticator
    @ObservationIgnored private let sleeper: any Sleeper
    @ObservationIgnored private let clipboard: ClipboardGuard
    @ObservationIgnored private let load: @MainActor () async throws -> String?
    @ObservationIgnored private let failure: (Error) -> Failure
    @ObservationIgnored private var generation = 0

    init(
        authenticator: any OwnerAuthenticator,
        sleeper: any Sleeper,
        clipboard: ClipboardGuard,
        load: @escaping @MainActor () async throws -> String?,
        failure: @escaping (Error) -> Failure
    ) {
        self.authenticator = authenticator
        self.sleeper = sleeper
        self.clipboard = clipboard
        self.load = load
        self.failure = failure
    }

    var revealedValue: String? {
        if case .revealed(let value) = state { return value }
        return nil
    }

    var isRevealed: Bool { revealedValue != nil }

    /// Hides a shown value, or asks for authentication and shows it.
    func toggle(reason: String) async {
        if isRevealed {
            hide()
        } else {
            await reveal(reason: reason)
        }
    }

    func reveal(reason: String) async {
        guard let value = await authenticatedValue(reason: reason) else { return }
        state = .revealed(value)
        generation += 1
        let current = generation
        try? await sleeper.sleep(for: Self.revealDuration)
        if generation == current, isRevealed {
            state = .hidden
        }
    }

    func hide() {
        generation += 1
        state = .hidden
    }

    func fail(_ failure: Failure) {
        state = .failed(failure)
    }

    /// Copies the value, authenticating first unless it is shown.
    func copy(reason: String, transform: (String) -> String = { $0 }) async -> Bool {
        let value: String
        if let shown = revealedValue {
            value = shown
        } else {
            guard let loaded = await authenticatedValue(reason: reason) else { return false }
            state = .hidden
            value = loaded
        }
        clipboard.copy(transform(value))
        return true
    }

    private func authenticatedValue(reason: String) async -> String? {
        let previous = state
        state = .authenticating
        do {
            try await authenticator.authenticate(reason: reason)
        } catch .cancelled {
            state = previous == .authenticating ? .hidden : previous
            return nil
        } catch .unavailable {
            state = .failed(.authenticationUnavailable)
            return nil
        } catch {
            state = .failed(.authenticationFailed)
            return nil
        }
        do {
            guard let loaded = try await load() else {
                state = .failed(.missing)
                return nil
            }
            return loaded
        } catch {
            state = .failed(failure(error))
            return nil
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

    public static let revealDuration: Duration = AuthenticatedReveal.revealDuration

    public var states: [Secret: State] {
        Secret.allCases.reduce(into: [:]) { result, secret in
            result[secret] = state(secret)
        }
    }
    /// The secret copied last, while its clipboard entry is still pending.
    public private(set) var lastCopied: Secret?

    /// The record whose secrets the model reads.
    public enum Owner: Hashable, Sendable {
        case host(UUID)
        case key(UUID)
        case savedPassword(UUID)
    }

    @ObservationIgnored private let reveals: [Secret: AuthenticatedReveal]
    public let owner: Owner

    public init(owner: Owner, environment: AppEnvironment) {
        self.owner = owner
        func reveal(_ load: @escaping @MainActor () async throws -> String?) -> AuthenticatedReveal {
            AuthenticatedReveal(
                authenticator: environment.authenticator,
                sleeper: environment.sleeper,
                clipboard: environment.clipboard,
                load: load,
                failure: Self.secretFailure)
        }
        switch owner {
        case .host(let id):
            reveals = [.password: reveal { try await environment.hosts.password(for: id) }]
        case .key(let id):
            reveals = [
                .privateKey: reveal { try await environment.keys.privateKey(for: id) },
                .passphrase: reveal { try await environment.keys.passphrase(for: id) },
            ]
        case .savedPassword(let id):
            reveals = [.password: reveal { try await environment.savedPasswords.password(for: id) }]
        }
    }

    public func state(_ secret: Secret) -> State {
        guard let reveal = reveals[secret] else { return .hidden }
        switch reveal.state {
        case .hidden: return .hidden
        case .authenticating: return .authenticating
        case .revealed(let value): return .revealed(value)
        case .failed(let failure): return .failed(Failure(failure))
        }
    }

    public func isRevealed(_ secret: Secret) -> Bool {
        reveals[secret]?.isRevealed ?? false
    }

    public func revealedValue(_ secret: Secret) -> String? {
        reveals[secret]?.revealedValue
    }

    /// Hides a shown secret, or asks for authentication and shows it.
    public func toggle(_ secret: Secret, reason: String) async {
        await reveals[secret]?.toggle(reason: reason)
    }

    public func reveal(_ secret: Secret, reason: String) async {
        await reveals[secret]?.reveal(reason: reason)
    }

    public func hide(_ secret: Secret) {
        reveals[secret]?.hide()
    }

    public func hideAll() {
        for secret in Secret.allCases { hide(secret) }
    }

    /// Copies the secret, authenticating first unless it is shown.
    public func copy(_ secret: Secret, reason: String) async {
        guard let reveal = reveals[secret] else { return }
        if await reveal.copy(reason: reason) {
            lastCopied = secret
        }
    }

    private static func secretFailure(_ error: Error) -> AuthenticatedReveal.Failure {
        switch error as? StoreError {
        case .secretMissing: .missing
        case .secretAccessDenied: .accessDenied
        case .secretStoreUnavailable: .storeUnavailable
        default: .readFailed
        }
    }
}

extension SecretRevealModel.Failure {
    init(_ failure: AuthenticatedReveal.Failure) {
        switch failure {
        case .authenticationUnavailable: self = .authenticationUnavailable
        case .authenticationFailed: self = .authenticationFailed
        case .missing: self = .missing
        case .accessDenied: self = .accessDenied
        case .storeUnavailable: self = .storeUnavailable
        case .readFailed: self = .readFailed
        }
    }
}
