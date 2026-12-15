import Foundation
import Observation
import TermosStore
import TermosTerminal

/// Offers to type the saved password into a sudo prompt of one terminal tab.
///
/// The offer follows the cursor line of the terminal: it exists while that line is a sudo
/// prompt the user has not answered, and nothing is sent until the user clicks or presses
/// Tab. The saved password is read from the secret store only then.
@MainActor
@Observable
public final class SudoFillOffer {
    public struct Offer: Equatable, Sendable {
        /// The `user@host` whose saved password would be sent.
        public let login: String
        let row: Int
        let shell: Int
    }

    /// Why a fill did not send the password. Shown until the next prompt is offered.
    public enum Failure: Equatable, Sendable {
        case store(StoreError)
        /// The login has no saved password any more, or its host changed after connecting.
        case unavailable
        case other
    }

    @ObservationIgnored private let session: Session
    @ObservationIgnored private let terminal: TerminalSession
    private var offer: Offer?
    public private(set) var failure: Failure?
    @ObservationIgnored private var dismissedRow: Int?
    /// The last output time when the password was sent for `dismissedRow`. Output after it
    /// makes a prompt on the same row a new one: in the alternate screen of tmux or screen the
    /// next prompt lands on the same row.
    @ObservationIgnored private var filledAfter: ContinuousClock.Instant?
    @ObservationIgnored private var lastInput: ContinuousClock.Instant?
    @ObservationIgnored private var inputCount = 0
    @ObservationIgnored private(set) var fillTask: Task<Void, Never>?

    public init(session: Session, terminal: TerminalSession) {
        self.session = session
        self.terminal = terminal
        terminal.onSettled = { [weak self] in self?.check() }
        terminal.onUpdate = { [weak self] in MainActor.assumeIsolated { self?.outputChanged() } }
        terminal.onUserInput = { [weak self] in self?.userTyped() }
        terminal.onTab = { [weak self] in self?.takeTab() ?? false }
    }

    /// The offer to show, or nil. It also ends with the shell it was made for.
    public var current: Offer? {
        guard let offer, session.state == .connected, session.reconnectCount == offer.shell else { return nil }
        return offer
    }

    /// Looks at the cursor line once the terminal has been quiet for a moment.
    func check() {
        guard session.state == .connected, let login = session.passwordLogin else {
            offer = nil
            return
        }
        guard let line = terminal.cursorLine(), SudoPrompt.matches(line.text) else {
            offer = nil
            dismissedRow = nil
            filledAfter = nil
            return
        }
        let answered = line.row == dismissedRow && !(filledAfter.map { terminal.lastUpdate > $0 } ?? false)
        guard !answered, !typedSincePrompt else {
            offer = nil
            return
        }
        if offer?.row != line.row { failure = nil }
        offer = Offer(login: login, row: line.row, shell: session.reconnectCount)
    }

    /// Input after the last output means the user already answers the prompt: its echo is off.
    private var typedSincePrompt: Bool {
        guard let lastInput else { return false }
        return lastInput >= terminal.lastUpdate
    }

    private func outputChanged() {
        guard let offer else { return }
        if !isPrompt(offer) { self.offer = nil }
    }

    private func isPrompt(_ offer: Offer) -> Bool {
        guard let line = terminal.cursorLine() else { return false }
        return line.row == offer.row && SudoPrompt.matches(line.text)
    }

    private func userTyped() {
        lastInput = .now
        inputCount += 1
        dismiss()
    }

    /// Hides the offer for this prompt. A later prompt is offered again.
    public func dismiss() {
        if let offer {
            dismissedRow = offer.row
            filledAfter = nil
        }
        offer = nil
    }

    public func dismissFailure() {
        failure = nil
    }

    private func takeTab() -> Bool {
        guard current != nil else { return false }
        fill()
        return true
    }

    /// Types the saved password and a newline into the prompt, if the cursor line is still
    /// that prompt now and after the password was read.
    public func fill() {
        guard let offer = current, isPrompt(offer) else {
            self.offer = nil
            return
        }
        dismissedRow = offer.row
        filledAfter = nil
        self.offer = nil
        failure = nil
        let typedBefore = inputCount
        fillTask = Task { [weak self] in
            await self?.send(for: offer, typedBefore: typedBefore)
        }
    }

    private func send(for offer: Offer, typedBefore: Int) async {
        let password: String?
        do {
            password = try await session.savedPassword()
        } catch {
            failure = (error as? StoreError).map(Failure.store) ?? .other
            return
        }
        guard let password else {
            failure = .unavailable
            return
        }
        guard inputCount == typedBefore, session.state == .connected, session.reconnectCount == offer.shell,
            isPrompt(offer)
        else { return }
        // The String cannot be wiped; the bytes handed to the shell are.
        var bytes = Data(password.utf8)
        bytes.append(0x0A)
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        try? await session.io.write(bytes)
        filledAfter = terminal.lastUpdate
    }
}
