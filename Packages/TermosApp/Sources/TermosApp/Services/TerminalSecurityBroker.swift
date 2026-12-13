import Foundation
import Observation
import TermosTerminal

/// A question a terminal asks before it acts on behalf of the server or a paste.
public enum TerminalSecurityQuestion: Equatable, Sendable {
    case paste(String)
    case clipboardWrite(String)
    case link(URL)
}

/// Answers the security questions of one terminal through the tab that shows it.
///
/// The terminal waits while a question is open. Closing the tab answers no.
@MainActor
@Observable
public final class TerminalSecurityBroker: TerminalSecurityDelegate {
    public private(set) var question: TerminalSecurityQuestion?
    /// The last request the terminal refused by itself, shown until dismissed.
    public private(set) var refusal: TerminalRequestRefusal?
    /// True once the user dismissed the notice of a failed input write. The next
    /// failure shows it again.
    public private(set) var inputFailureDismissed = false
    @ObservationIgnored private var waiter: CheckedContinuation<Bool, Never>?

    public init() {}

    public func confirmClipboardWrite(text: String) async -> Bool {
        await ask(.clipboardWrite(text))
    }

    public func confirmLinkOpen(url: URL) async -> Bool {
        await ask(.link(url))
    }

    public func confirmPaste(text: String) async -> Bool {
        await ask(.paste(text))
    }

    public func terminalRequestRefused(_ refusal: TerminalRequestRefusal) {
        self.refusal = refusal
    }

    public func terminalInputFailed(_ error: any Error) {
        inputFailureDismissed = false
    }

    public func dismissInputFailure() {
        inputFailureDismissed = true
    }

    public func answer(_ allowed: Bool) {
        question = nil
        let waiter = waiter
        self.waiter = nil
        waiter?.resume(returning: allowed)
    }

    public func dismissRefusal() {
        refusal = nil
    }

    private func ask(_ question: TerminalSecurityQuestion) async -> Bool {
        // The terminal asks one question at a time; a stale waiter is answered no.
        answer(false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.question = question
                self.waiter = continuation
            }
        } onCancel: {
            Task { @MainActor in self.answer(false) }
        }
    }
}
