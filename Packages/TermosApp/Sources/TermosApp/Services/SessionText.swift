import Foundation
import TermosCore
import TermosDesign
import TermosSession
import TermosSSH
import TermosStore

/// Localized text for session and forward states and failures.
extension Localizer {
    /// The message of an SSH, session or forward failure.
    func message(for error: any DomainError) -> String {
        switch error {
        case let error as SSHError: message(for: error)
        case SessionFailure.ssh(let error) as SessionFailure: message(for: error)
        case let failure as ForwardFailure: message(for: failure)
        default: message(forKey: error.messageKey)
        }
    }

    func message(for failure: ForwardFailure) -> String {
        switch failure {
        case .rule(_, .localPortInUse, let port, let holder?):
            self(.sshErrorForwardFailedLocalPortInUseHolder, String(port), holder.processName, String(holder.pid))
        case .rule(_, _, let port, _): message(forKey: failure.messageKey, port: port)
        case .connection(.ssh(let error)): message(for: error)
        default: message(forKey: failure.messageKey)
        }
    }

    func message(for error: SSHError) -> String {
        switch error {
        case .localPortInUse(let port, let holder?):
            self(.sshErrorForwardFailedLocalPortInUseHolder, String(port), holder.processName, String(holder.pid))
        case .localPortInUse(let port, nil):
            self(.sshErrorForwardFailedLocalPortInUse, String(port))
        case .authenticationMethodsUnsupported(_, let offered) where !offered.isEmpty:
            self(.sshErrorAuthenticationMethodsUnsupportedOffered, offered.map(methodName).formatted(.list(type: .and).locale(locale)))
        case .proxyFailed(let jump, let target):
            self(.sshErrorProxyFailedHosts, jump.host, target.host)
        default:
            message(forKey: error.messageKey)
        }
    }

    /// A readable name for an SSH authentication method such as publickey.
    private func methodName(_ method: String) -> String {
        switch method {
        case "publickey": self(.sshMethodPublicKey)
        case "password": self(.sshMethodPassword)
        case "keyboard-interactive": self(.sshMethodKeyboardInteractive)
        default: method
        }
    }

    private func message(forKey messageKey: String, port: Int? = nil) -> String {
        guard let key = L10n(rawValue: messageKey) else { return self(.errorUnexpected) }
        if let port { return self(key, String(port)) }
        return self(key)
    }

    /// "3 s" or "1 min" until `date`, at least one second.
    func countdown(to date: Date, now: Date) -> String {
        let seconds = max(1, Int(date.timeIntervalSince(now).rounded(.up)))
        return Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .narrow, maximumUnitCount: 1).locale(locale))
    }

    /// "2h 14m" since `date`.
    func elapsed(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        let allowed: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
        return Duration.seconds(seconds).formatted(.units(allowed: allowed, width: .narrow, maximumUnitCount: 2).locale(locale))
    }
}

enum SessionMarkers {
    /// The lines a session prints into its terminal, in the language of `localizer`.
    static func messages(_ localizer: Localizer) -> SessionMessages {
        let time: @Sendable (Date) -> String = { $0.formatted(Date.FormatStyle(date: .omitted, time: .standard).locale(localizer.locale)) }
        return SessionMessages(
            connectionLost: { localizer(.sessionMarkerLost, time($0)) },
            reconnected: { localizer(.sessionMarkerReconnected, time($0)) },
            disconnected: { localizer(.sessionMarkerDisconnected, time($0)) })
    }
}

/// How a session state is drawn in tabs, cards and lists.
struct SessionStatusText {
    var status: ConnectionStatus
    var text: String
    /// Shorter text for the tab capsule; nil when the status ring says enough.
    var tabText: String?

    @MainActor
    init(_ state: SessionState, localizer l: Localizer, now: Date) {
        switch state {
        case .connecting:
            status = .connecting
            text = l(.sessionStatusConnecting)
            tabText = text
        case .waitingForUser:
            status = .connecting
            text = l(.sessionStatusWaiting)
            tabText = text
        case .connected:
            status = .connected
            text = l(.sessionStatusLive)
            tabText = nil
        case .reconnecting(_, let next):
            status = .connecting
            if let next, next > now {
                text = l(.sessionStatusReconnectingIn, l.countdown(to: next, now: now))
            } else {
                text = l(.sessionStatusReconnecting)
            }
            tabText = text
        case .disconnected(.exited):
            status = .idle
            text = l(.sessionStatusExited)
            tabText = text
        case .disconnected:
            status = .idle
            text = l(.sessionStatusDisconnected)
            tabText = text
        case .failed:
            status = .failed
            text = l(.sessionStatusFailed)
            tabText = text
        }
    }
}

/// How a forward state is drawn in rows and panels.
struct ForwardStatusText {
    var status: ConnectionStatus
    var text: String
    /// The failure in words, or the ports a remote forward listens on at the server.
    var detail: String?

    @MainActor
    init(_ state: ForwardState, kind: ForwardKind, enabled: Bool, localizer l: Localizer) {
        detail = nil
        switch state {
        case .inactive:
            status = .idle
            text = enabled ? l(.forwardStateInactive) : l(.forwardIntentOff)
        case .starting:
            status = .connecting
            text = l(.forwardStateStarting)
        case .waitingForUser:
            status = .connecting
            text = l(.forwardStateWaiting)
        case .active(let ports, _):
            status = .connected
            text = l(.forwardStateRunning)
            let serverPorts = kind == .remote ? ports.values.sorted() : []
            if !serverPorts.isEmpty {
                detail = serverPorts.map { l(.forwardRemotePort, String($0)) }.joined(separator: ", ")
            }
        case .reconnecting:
            status = .connecting
            text = l(.forwardStateReconnecting)
        case .failed(let failure):
            status = .failed
            text = l(.forwardStateFailed)
            detail = l.message(for: failure)
        }
    }
}
