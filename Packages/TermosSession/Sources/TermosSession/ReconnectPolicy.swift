import Foundation
import TermosSSH

/// Bounded exponential backoff with jitter for connections that were lost after they worked.
public struct ReconnectPolicy: Sendable, Equatable {
    /// Delay before the first retry.
    public var base: Duration
    /// Longest delay between two retries.
    public var cap: Duration
    /// Attempts after a loss before the session or forward gives up.
    public var maxAttempts: Int
    /// A connection that stayed up this long starts again from the first attempt.
    public var stablePeriod: Duration
    /// Share of a delay that jitter may remove, from 0 to 1. Jitter only shortens a delay.
    public var jitter: Double

    public init(base: Duration, cap: Duration, maxAttempts: Int, stablePeriod: Duration, jitter: Double) {
        self.base = base
        self.cap = cap
        self.maxAttempts = maxAttempts
        self.stablePeriod = stablePeriod
        self.jitter = min(max(jitter, 0), 1)
    }

    public static let sessions = ReconnectPolicy(
        base: .seconds(2), cap: .seconds(60), maxAttempts: 8, stablePeriod: .seconds(60), jitter: 0.25)
    public static let forwards = ReconnectPolicy(
        base: .seconds(1), cap: .seconds(30), maxAttempts: 6, stablePeriod: .seconds(60), jitter: 0.25)

    /// The wait before `attempt`, counted from 1. `random` is a value in 0..<1.
    public func delay(forAttempt attempt: Int, random: Double) -> Duration {
        let exponent = min(max(attempt - 1, 0), 30)
        let raw = base * (1 << exponent)
        let bounded = min(raw, cap)
        return bounded * (1 - jitter * min(max(random, 0), 1))
    }

    /// Whether another attempt with the same credentials and trust can succeed. Failures of
    /// authentication, keys and host trust need the user.
    public static func isRetryable(_ error: SSHError) -> Bool {
        switch error {
        case .connectionRefused, .timedOut, .dnsFailure, .connectionClosed, .networkUnreachable, .proxyFailed,
            .connectionLost, .sessionFailed, .execQueueFull, .unknown:
            true
        case .authenticationFailed, .tooManyAuthenticationFailures, .authenticationMethodsUnsupported,
            .missingTool, .keyLoadFailed, .agentUnavailable, .hostKeyRejected, .hostKeyChanged, .invalidTrustStore,
            .invalidHost, .invalidUsername, .invalidPort,
            .trustChangedDuringConnect, .forwardFailed, .localPortInUse, .cancelled:
            false
        }
    }
}

/// Time for the engines, replaceable in tests.
public protocol EngineClock: Sendable {
    var now: Date { get }
    func sleep(for duration: Duration) async throws
    /// A value in 0..<1 for jitter.
    func random() -> Double
}

public struct SystemEngineClock: EngineClock {
    public init() {}
    public var now: Date { Date() }
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
    public func random() -> Double { Double.random(in: 0..<1) }
}

/// Counts attempts after a loss and resets once a connection was stable.
struct BackoffCounter {
    let policy: ReconnectPolicy
    private(set) var attempt = 0

    init(policy: ReconnectPolicy) {
        self.policy = policy
    }

    /// Call when a working connection is lost.
    mutating func noteLoss(connectedSince: Date?, now: Date) {
        if let connectedSince, Duration.seconds(now.timeIntervalSince(connectedSince)) >= policy.stablePeriod {
            attempt = 0
        }
    }

    /// The next attempt number, or nil when the policy gives up.
    mutating func next() -> Int? {
        guard attempt < policy.maxAttempts else { return nil }
        attempt += 1
        return attempt
    }

    mutating func reset() { attempt = 0 }
}

/// Waits and tries again after a loss, until `attempt` returns nil or `nextAttempt` has no
/// further attempt. `attempt` returns the cause when the next one should follow.
/// `waiting` gets the time of an attempt before the wait for it and nil when it starts.
@MainActor
func reconnect<Cause>(
    after cause: Cause,
    policy: ReconnectPolicy,
    clock: any EngineClock,
    signal: RetrySignal,
    nextAttempt: () -> Int?,
    isStopped: () -> Bool,
    waiting: (_ attempt: Int, _ nextRetry: Date?) -> Void,
    gaveUp: (Cause) -> Void,
    attempt: @MainActor () async -> Cause?
) async {
    var cause = cause
    while true {
        guard let number = nextAttempt() else { return gaveUp(cause) }
        let delay = policy.delay(forAttempt: number, random: clock.random())
        if isStopped() { return }
        waiting(number, clock.now.addingTimeInterval(delay.seconds))
        await signal.pause(delay, clock: clock)
        if isStopped() { return }
        waiting(number, nil)
        guard let next = await attempt() else { return }
        cause = next
    }
}
