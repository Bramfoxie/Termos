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

/// The token, snippets and per-host agent settings of the AI access screen and settings pane.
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

    public static let revealDuration: Duration = .seconds(30)
    /// Shown in place of the token until it is revealed.
    public static let concealed = String(repeating: "\u{2022}", count: 12)

    public private(set) var token: TokenState = .hidden
    public var client: AIClientKind = .claudeCode
    /// What was copied last, while its clipboard entry is pending.
    public private(set) var lastCopied: CopyTarget?
    public private(set) var policyError: String?

    public enum CopyTarget: Equatable, Sendable {
        case token
        case snippet(AIClientKind)
    }

    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored private var generation = 0

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    public var settings: AppSettings { environment.settings }
    public var center: AIAccessCenter { environment.aiAccess }
    public var serverState: AIServerState { center.serverState }
    public var endpoint: String { center.endpoint }

    public var revealedToken: String? {
        if case .revealed(let value) = token { return value }
        return nil
    }

    /// The snippet for `client`, with the token concealed unless it is shown.
    public func snippet(for client: AIClientKind) -> String {
        client.snippet(endpoint: endpoint, token: revealedToken ?? Self.concealed)
    }

    public func toggleToken(reason: String) async {
        if revealedToken != nil {
            hideToken()
            return
        }
        guard let value = await authenticatedToken(reason: reason) else { return }
        token = .revealed(value)
        generation += 1
        let current = generation
        try? await environment.sleeper.sleep(for: Self.revealDuration)
        if generation == current, revealedToken != nil { token = .hidden }
    }

    public func hideToken() {
        generation += 1
        token = .hidden
    }

    public func copyToken(reason: String) async {
        guard let value = await tokenForCopy(reason: reason) else { return }
        environment.clipboard.copy(value)
        lastCopied = .token
    }

    public func copySnippet(_ client: AIClientKind, reason: String) async {
        guard let value = await tokenForCopy(reason: reason) else { return }
        environment.clipboard.copy(client.snippet(endpoint: endpoint, token: value))
        lastCopied = .snippet(client)
    }

    /// Makes a new token; agents need the new one to connect again.
    public func rotateToken() async {
        hideToken()
        do {
            try await center.rotateToken()
        } catch StoreError.secretAccessDenied {
            token = .failed(.accessDenied)
        } catch {
            token = .failed(.storeUnavailable)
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

    private func tokenForCopy(reason: String) async -> String? {
        if let shown = revealedToken { return shown }
        guard let value = await authenticatedToken(reason: reason) else { return nil }
        token = .hidden
        return value
    }

    private func authenticatedToken(reason: String) async -> String? {
        let previous = token
        token = .authenticating
        do {
            try await environment.authenticator.authenticate(reason: reason)
        } catch .cancelled {
            token = previous == .authenticating ? .hidden : previous
            return nil
        } catch .unavailable {
            token = .failed(.authenticationUnavailable)
            return nil
        } catch {
            token = .failed(.authenticationFailed)
            return nil
        }
        do {
            return try await center.loadToken()
        } catch StoreError.secretAccessDenied {
            token = .failed(.accessDenied)
            return nil
        } catch {
            token = .failed(.storeUnavailable)
            return nil
        }
    }
}
