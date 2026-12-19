import Foundation
import Observation
import TermosAI
import TermosStore

/// MCP clients with a ready configuration snippet.
public enum AIClientKind: String, CaseIterable, Identifiable, Sendable {
    case claudeCode
    case codex
    case cursor
    case vsCode
    case generic

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .vsCode: "VS Code"
        case .generic: "JSON"
        }
    }

    /// Where the snippet goes, shown under it. Paths are the clients' own.
    public var location: String {
        switch self {
        case .claudeCode: "Terminal"
        case .codex: "~/.codex/config.toml"
        case .cursor: "~/.cursor/mcp.json"
        case .vsCode: ".vscode/mcp.json"
        case .generic: "mcpServers"
        }
    }

    public func snippet(endpoint: String, token: String) -> String {
        switch self {
        case .claudeCode:
            return "claude mcp add --transport http termos \(endpoint) --header \"Authorization: Bearer \(token)\""
        case .codex:
            return """
            [mcp_servers.termos]
            url = "\(endpoint)"
            http_headers = { "Authorization" = "Bearer \(token)" }
            """
        case .cursor:
            return """
            {
              "mcpServers": {
                "termos": {
                  "url": "\(endpoint)",
                  "headers": { "Authorization": "Bearer \(token)" }
                }
              }
            }
            """
        case .vsCode:
            return """
            {
              "servers": {
                "termos": {
                  "type": "http",
                  "url": "\(endpoint)",
                  "headers": { "Authorization": "Bearer \(token)" }
                }
              }
            }
            """
        case .generic:
            return """
            {
              "mcpServers": {
                "termos": {
                  "type": "http",
                  "url": "\(endpoint)",
                  "headers": { "Authorization": "Bearer \(token)" }
                }
              }
            }
            """
        }
    }
}

/// The token, snippets and per-host agent settings of the AI access settings pane.
///
/// The token is shown or copied only after the device owner confirms, and a snippet that
/// contains it is copied the same way. A shown token hides again after `revealDuration`.
@MainActor
@Observable
public final class AIAccessModel {
    public enum TokenState: Equatable, Sendable {
        case hidden
        case authenticating
        case revealed(String)
        case failed(Failure)
    }

    public enum Failure: Equatable, Sendable {
        case authenticationUnavailable
        case authenticationFailed
        /// The system did not allow the read. The token is still saved.
        case accessDenied
        case storeUnavailable
    }

    public static let revealDuration: Duration = AuthenticatedReveal.revealDuration
    /// Shown in place of the token until it is revealed.
    public static let concealed = String(repeating: "\u{2022}", count: 12)

    public var token: TokenState {
        switch tokenReveal.state {
        case .hidden: return .hidden
        case .authenticating: return .authenticating
        case .revealed(let value): return .revealed(value)
        case .failed(let failure): return .failed(Failure(failure))
        }
    }
    public var client: AIClientKind = .claudeCode
    /// What was copied last, while its clipboard entry is pending.
    public private(set) var lastCopied: CopyTarget?
    public private(set) var policyError: String?

    public enum CopyTarget: Equatable, Sendable {
        case token
        case snippet(AIClientKind)
    }

    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored private let tokenReveal: AuthenticatedReveal

    public init(environment: AppEnvironment) {
        self.environment = environment
        tokenReveal = AuthenticatedReveal(
            authenticator: environment.authenticator,
            sleeper: environment.sleeper,
            clipboard: environment.clipboard,
            load: { try await environment.aiAccess.loadToken() },
            failure: Self.tokenFailure)
    }

    private static func tokenFailure(_ error: Error) -> AuthenticatedReveal.Failure {
        (error as? StoreError) == .secretAccessDenied ? .accessDenied : .storeUnavailable
    }

    public var settings: AppSettings { environment.settings }
    public var center: AIAccessCenter { environment.aiAccess }
    public var serverState: AIServerState { center.serverState }
    public var endpoint: String { center.endpoint }

    public var revealedToken: String? {
        tokenReveal.revealedValue
    }

    /// The snippet for `client`, with the token concealed unless it is shown.
    public func snippet(for client: AIClientKind) -> String {
        client.snippet(endpoint: endpoint, token: revealedToken ?? Self.concealed)
    }

    public func toggleToken(reason: String) async {
        await tokenReveal.toggle(reason: reason)
    }

    public func hideToken() {
        tokenReveal.hide()
    }

    public func copyToken(reason: String) async {
        if await tokenReveal.copy(reason: reason) {
            lastCopied = .token
        }
    }

    public func copySnippet(_ client: AIClientKind, reason: String) async {
        let endpoint = endpoint
        if await tokenReveal.copy(reason: reason, transform: { client.snippet(endpoint: endpoint, token: $0) }) {
            lastCopied = .snippet(client)
        }
    }

    /// Makes a new token; agents need the new one to connect again.
    public func rotateToken() async {
        hideToken()
        do {
            try await center.rotateToken()
        } catch StoreError.secretAccessDenied {
            tokenReveal.fail(.accessDenied)
        } catch {
            tokenReveal.fail(.storeUnavailable)
        }
    }

    /// Starts the server again after it stopped because the token could not be read.
    public func retryServer() async {
        await center.configurationChanged(enabled: settings.aiEnabled, port: settings.aiPort)
    }

    public func setEnabled(_ enabled: Bool) async {
        settings.aiEnabled = enabled
        await center.configurationChanged(enabled: enabled, port: settings.aiPort)
    }

    public func setPort(_ port: Int) async {
        guard port != settings.aiPort else { return }
        settings.aiPort = port
        if settings.aiEnabled { await center.configurationChanged(enabled: true, port: settings.aiPort) }
    }

    public func setVisible(_ visible: Bool, host id: UUID) async {
        await editHost(id) { $0.aiVisible = visible }
    }

    public func setConfirmation(_ confirmation: HostCommandConfirmation, host id: UUID) async {
        await editHost(id) { $0.aiConfirmation = confirmation }
    }

    public func setTab(_ tab: HostAITabVisibility, host id: UUID) async {
        await editHost(id) { $0.aiTab = tab }
    }

    private func editHost(_ id: UUID, change: @Sendable (inout HostEdit) -> Void) async {
        do {
            _ = try await HostEdit.modify(id, in: environment.hosts, change)
            policyError = nil
        } catch {
            policyError = environment.settings.localizer.message(for: error)
        }
        await environment.library.reload()
    }

}

extension AIAccessModel.Failure {
    init(_ failure: AuthenticatedReveal.Failure) {
        switch failure {
        case .authenticationUnavailable: self = .authenticationUnavailable
        case .authenticationFailed: self = .authenticationFailed
        case .accessDenied: self = .accessDenied
        case .storeUnavailable: self = .storeUnavailable
        case .missing, .readFailed: self = .storeUnavailable
        }
    }
}
