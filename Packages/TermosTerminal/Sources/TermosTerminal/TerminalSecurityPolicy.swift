import Foundation

/// What the terminal does about an untrusted request without asking.
public enum SecurityApproval: Sendable, Equatable, Hashable {
    case allowed
    case denied
    case needsApproval
}

/// Policy for terminal escape hatch requests, with safe defaults.
///
/// Clipboard reads back to the server are always denied and Sixel reporting
/// is always off; neither has a setting. Decisions that need the user go
/// through `TerminalSecurityDelegate` so the app shows its own dialogs. With
/// no delegate, every decision that needs the user is denied.
///
/// Image limits are captured by the session at creation: SwiftTerm exposes
/// no public API to adjust them on a running terminal, so changing the
/// image rules requires a new session.
public struct TerminalSecurityPolicy: Sendable, Equatable, Hashable {
    /// What a server OSC 52 clipboard write does. Default asks.
    public var clipboardWrite: ClipboardWriteRule = .ask
    /// Link schemes that open without asking, compared case-insensitively.
    public var allowedLinkSchemes: Set<String> = ["https", "http", "ssh", "mailto"]
    /// Link schemes that never open, even with a delegate. Script and data
    /// URLs are never legitimate terminal link targets.
    public var deniedLinkSchemes: Set<String> = ["javascript", "data", "vbscript"]
    /// Whether a risky paste is previewed and confirmed first. Default on.
    public var confirmMultilinePaste = true
    /// Whether Kitty inline images render. Off disables them entirely.
    public var allowKittyImages = true
    /// Per screen cap for Kitty image storage. Default 32 MiB.
    public var maxKittyImageBytesPerScreen: Int = 32 * 1024 * 1024

    public init() {}

    /// Synchronous part of the OSC 52 decision: what happens with no dialog.
    public func clipboardWriteApproval() -> SecurityApproval {
        switch clipboardWrite {
        case .allow: return .allowed
        case .deny: return .denied
        case .ask: return .needsApproval
        }
    }

    /// Allowlisted schemes open directly, denylisted schemes never open,
    /// everything else asks. An empty or unparseable link also asks rather
    /// than opening blind. Unsafe file targets are additionally blocked by
    /// SwiftTerm's checked opener even when the scheme is allowlisted.
    public func linkApproval(for link: String) -> SecurityApproval {
        guard let scheme = URL(string: link)?.scheme?.lowercased(),
              !scheme.isEmpty
        else {
            return .needsApproval
        }
        if deniedLinkSchemes.contains(scheme) {
            return .denied
        }
        return allowedLinkSchemes.contains(scheme) ? .allowed : .needsApproval
    }

    /// Whether pasting `text` needs a preview and confirmation first: it
    /// carries a line break (so it could run as commands on arrival) or an
    /// embedded control character other than tab. A single trailing newline
    /// still counts, since that alone auto-executes a one line paste.
    public func pasteNeedsConfirmation(_ text: String) -> Bool {
        guard confirmMultilinePaste else { return false }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D:
                return true
            case 0x09:
                continue
            case 0x00...0x1F, 0x7F:
                return true
            default:
                continue
            }
        }
        return false
    }
}

/// What a server OSC 52 clipboard write does.
public enum ClipboardWriteRule: Sendable, Equatable, Hashable {
    case deny
    case ask
    case allow
}

/// Shows the app's own dialogs for terminal security decisions.
///
/// Called on behalf of untrusted terminal output. Implementations present a
/// dialog and return the user's answer; returning false denies the request.
public protocol TerminalSecurityDelegate: Sendable {
    /// A server asked to replace the clipboard with `text`.
    func confirmClipboardWrite(text: String) async -> Bool
    /// The user activated a link outside the allowlist.
    func confirmLinkOpen(url: URL) async -> Bool
    /// The user pasted text that could run as commands.
    func confirmPaste(text: String) async -> Bool
}
