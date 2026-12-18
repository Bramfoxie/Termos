import Foundation

/// What the terminal does about an untrusted request without asking.
public enum SecurityApproval: Sendable, Equatable, Hashable {
    case allowed
    case denied
    case needsApproval
}

/// Policy for terminal escape hatch requests, with safe defaults.
///
/// Clipboard reads back to the server are always denied. The app presents
/// approval dialogs through `TerminalSecurityDelegate`. Without a delegate,
/// links and clipboard writes are denied.
///
/// Graphics decoders are disabled for every session.
public struct TerminalSecurityPolicy: Sendable, Equatable, Hashable {
    private static let supportedLinkSchemes: Set<String> = ["http", "https", "ssh", "sftp", "mailto", "file"]

    /// What a server OSC 52 clipboard write does. Default asks.
    public var clipboardWrite: ClipboardWriteRule = .ask
    /// Schemes eligible for delegate approval. The host can narrow the built-in list.
    public var allowedLinkSchemes = Self.supportedLinkSchemes
    /// Additional schemes that the host blocks before asking the delegate.
    public var deniedLinkSchemes: Set<String> = ["javascript", "data", "vbscript"]
    /// Whether a risky paste is previewed and confirmed first. Default on.
    public var confirmMultilinePaste = true
    public init() {}

    /// Synchronous part of the OSC 52 decision: what happens with no dialog.
    public func clipboardWriteApproval() -> SecurityApproval {
        switch clipboardWrite {
        case .allow: return .allowed
        case .deny: return .denied
        case .ask: return .needsApproval
        }
    }

    /// A supported URL requires delegate approval. File URLs need an absolute path.
    public func linkApproval(for link: String) -> SecurityApproval {
        linkCandidate(link) == nil ? .denied : .needsApproval
    }

    func linkCandidate(_ link: String) -> URL? {
        guard let url = URL(string: link, encodingInvalidCharacters: false),
              url.absoluteString.utf8.elementsEqual(link.utf8),
              let scheme = url.scheme?.lowercased(),
              Self.supportedLinkSchemes.contains(scheme),
              allowedLinkSchemes.contains(scheme),
              !deniedLinkSchemes.contains(scheme) else { return nil }
        if url.isFileURL {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.percentEncodedPath.hasPrefix("/") else { return nil }
        }
        return url
    }

    /// Whether pasting `text` needs a preview and confirmation first: it
    /// carries a line break (so it could run as commands on arrival), an
    /// embedded control character other than tab, or a hidden character
    /// (see `TerminalTextVisibility`). A single trailing newline still
    /// counts, since that alone auto-executes a one line paste.
    public func pasteNeedsConfirmation(_ text: String) -> Bool {
        guard confirmMultilinePaste else { return false }
        if TerminalTextVisibility.hasHiddenCharacters(text) { return true }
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

/// Characters that change how text looks or reads without being seen:
/// controls other than tab and line feed, C1 controls, bidirectional
/// marks and overrides, and zero-width characters.
public enum TerminalTextVisibility {
    public static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x08, 0x0B...0x1F, 0x7F...0x9F:
            true
        case 0x00AD, 0x061C, 0x180E, 0x200B...0x200F, 0x202A...0x202E,
            0x2060...0x2064, 0x2066...0x2069, 0xFEFF:
            true
        default:
            false
        }
    }

    public static func hasHiddenCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isHidden)
    }

    /// The text with every hidden character written as its code point,
    /// such as U+202E in angle brackets, so a preview shows what will act.
    /// Tab and line feed stay as they are.
    public static func visible(_ text: String) -> String {
        guard hasHiddenCharacters(text) else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count + 16)
        for scalar in text.unicodeScalars {
            if isHidden(scalar) {
                var digits = String(scalar.value, radix: 16, uppercase: true)
                while digits.count < 4 { digits = "0" + digits }
                result += "\u{27E8}U+" + digits + "\u{27E9}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

/// What a server OSC 52 clipboard write does.
public enum ClipboardWriteRule: Sendable, Equatable, Hashable {
    case deny
    case ask
    case allow
}

public enum TerminalApprovalRequest: Sendable, Equatable {
    case paste
    case link
    case clipboardWrite
}

public enum TerminalRequestRefusal: Sendable, Equatable {
    case pasteTooLarge(maximumBytes: Int)
    case approvalPending(TerminalApprovalRequest)
}

/// Shows the app's own dialogs for terminal security decisions.
///
/// Called on behalf of untrusted terminal output. Implementations present a
/// dialog and return the user's answer; returning false denies the request.
public protocol TerminalSecurityDelegate: Sendable {
    /// A server asked to replace the clipboard with `text`.
    func confirmClipboardWrite(text: String) async -> Bool
    /// The user activated a link. The URL is the exact value passed to the opener.
    func confirmLinkOpen(url: URL) async -> Bool
    /// The user pasted text that could run as commands.
    func confirmPaste(text: String) async -> Bool
    /// The host can show the reason a paste or approval request was skipped.
    @MainActor func terminalRequestRefused(_ refusal: TerminalRequestRefusal)
    /// A write of keyboard input or a paste failed. The session keeps accepting
    /// input and sends later input to the same `TerminalIO`.
    @MainActor func terminalInputFailed(_ error: any Error)
}

public extension TerminalSecurityDelegate {
    @MainActor func terminalRequestRefused(_ refusal: TerminalRequestRefusal) {}
    @MainActor func terminalInputFailed(_ error: any Error) {}
}
