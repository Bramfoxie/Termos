import Foundation
import TermosSSH
import TermosStore

/// Text that a session prints into its own terminal. The app passes localized values.
public struct SessionMessages: Sendable {
    /// Printed when a working connection is lost and reconnection starts.
    public var connectionLost: @Sendable (Date) -> String
    /// Printed when a new shell replaces a lost or ended one in the same tab.
    public var reconnected: @Sendable (Date) -> String
    /// Printed when the session was disconnected on purpose, such as on screen lock.
    public var disconnected: @Sendable (Date) -> String

    public init(
        connectionLost: @escaping @Sendable (Date) -> String,
        reconnected: @escaping @Sendable (Date) -> String,
        disconnected: @escaping @Sendable (Date) -> String
    ) {
        self.connectionLost = connectionLost
        self.reconnected = reconnected
        self.disconnected = disconnected
    }

    public static let english = SessionMessages(
        connectionLost: { _ in "Connection lost. Reconnecting." },
        reconnected: { date in "Reconnected at \(date.formatted(date: .omitted, time: .standard))" },
        disconnected: { _ in "Disconnected." })

    /// The marker as terminal output: on its own line, in bright black.
    /// The dim attribute averages foreground and background, which fails
    /// contrast in the light palette; bright black is the dim tone.
    static func line(_ text: String) -> Data {
        let clean = text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        return Data("\r\n\u{1B}[0m\u{1B}[90m-- \(String(String.UnicodeScalarView(clean))) --\u{1B}[0m\r\n".utf8)
    }
}

/// Dependencies shared by every session and forward.
@MainActor
final class SessionContext {
    let pool: ConnectionPool
    let resolver: any RouteResolving
    let hosts: (any HostRepository)?
    let forwards: (any ForwardRepository)?
    let clock: any EngineClock
    let messages: SessionMessages
    let sessionPolicy: ReconnectPolicy
    let forwardPolicy: ReconnectPolicy
    let transferPolicy: ReconnectPolicy
    let terminalType: String

    init(
        pool: ConnectionPool, resolver: any RouteResolving, hosts: (any HostRepository)?,
        forwards: (any ForwardRepository)?, clock: any EngineClock, messages: SessionMessages,
        sessionPolicy: ReconnectPolicy, forwardPolicy: ReconnectPolicy, transferPolicy: ReconnectPolicy = .transfers,
        terminalType: String
    ) {
        self.pool = pool
        self.resolver = resolver
        self.hosts = hosts
        self.forwards = forwards
        self.clock = clock
        self.messages = messages
        self.sessionPolicy = sessionPolicy
        self.forwardPolicy = forwardPolicy
        self.transferPolicy = transferPolicy
        self.terminalType = terminalType
    }
}

/// Classifies any error from a connect into a typed failure.
func sessionFailure(_ error: any Error) -> SessionFailure {
    switch error {
    case let failure as SessionFailure: failure
    case let ssh as SSHError: .ssh(ssh)
    case is CancellationError: .ssh(.cancelled)
    default: .ssh(.unknown(text: String(describing: type(of: error))))
    }
}

/// Waits for `duration` or until `signal` fires, whichever is first.
@MainActor
final class RetrySignal {
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        waiter?.resume()
        waiter = nil
    }

    func pause(_ duration: Duration, clock: any EngineClock) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await clock.sleep(for: duration) }
            group.addTask { [weak self] in await self?.wait() }
            await group.next()
            group.cancelAll()
        }
        fire()
    }

    private func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                waiter?.resume()
                waiter = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.fire() }
        }
    }
}
