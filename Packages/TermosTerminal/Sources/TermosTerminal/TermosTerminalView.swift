import AppKit
import SwiftTerm

/// The SwiftTerm view a `TerminalSession` owns.
///
/// Adds three host hooks to the stock terminal: a paste gate for multiline
/// confirmation, a file drop reporter, and font size shortcuts. Selection,
/// copy, paste, and the find bar keep their standard behaviors.
///
/// Paste gating covers every user paste path (`paste(_:)` handles menu and
/// keyboard pastes; programmatic callers must use `sendPasteText`). The
/// inherited `pastePrimarySelection` and direct `pasteText` calls bypass
/// confirmation, but neither fires on its own: copy-on-select stays off,
/// middle-click reports to the terminal mouse protocol, and nothing in
/// this package calls them (verified by search). The commit sends the exact
/// previewed bytes and rejects a pasteboard that changed mid-dialog.
public final class TermosTerminalView: SwiftTerm.TerminalView {
    /// Returns true when it takes over this paste; `commit` then sends the
    /// captured text after the user approves.
    public var pasteGate: ((String, @escaping () -> Void) -> Bool)?
    /// Receives file URLs dropped on the terminal, in drop order.
    public var dropHandler: (([URL]) -> Void)?
    /// Receives +1, -1, or 0 (reset) from the font size shortcuts.
    public var fontSizeHandler: ((CGFloat) -> Void)?
    /// Fires when the view joins or leaves a window.
    public var didMoveToWindowHandler: (() -> Void)?

    private var dropTypesRegistered = false

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        didMoveToWindowHandler?()
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if !dropTypesRegistered {
            dropTypesRegistered = true
            registerForDraggedTypes([.fileURL])
        }
    }

    public override func paste(_ sender: Any) {
        let board = NSPasteboard.general
        let text = board.string(forType: .string) ?? ""
        let generation = board.changeCount
        // The commit carries the previewed bytes, not a re-read: a changed
        // pasteboard (a copy, or an OSC 52 write racing the dialog) denies
        // instead of sending unapproved commands.
        if let gate = pasteGate, gate(text, { [weak self, text, generation] in self?.commitPaste(text, generation: generation, verifyBoard: true) }) {
            return
        }
        super.paste(sender)
    }

    /// Sends the exact previewed bytes. For clipboard pastes the pasteboard
    /// must still hold those bytes; a mismatch denies, since the approved
    /// text is gone either way. Uses the inherited terminal paste path
    /// directly (no re-read), so the bytes match the confirmation dialog.
    @MainActor
    private func commitPaste(_ text: String, generation: Int, verifyBoard: Bool) {
        if verifyBoard {
            let board = NSPasteboard.general
            guard board.changeCount == generation, board.string(forType: .string) == text else { return }
        }
        super.pasteText(text)
    }

    /// Pastes programmatically supplied text through the confirmation gate
    /// before reaching the inherited terminal paste path (bracketed paste
    /// and safety policy). Hosts must call this instead of the inherited
    /// `pasteText`: the base method is not overridable from this module, so
    /// direct calls bypass confirmation. The session itself never calls the
    /// base path except through the gate below.
    @MainActor
    public func sendPasteText(_ text: String) {
        if let gate = pasteGate, gate(text, { [weak self, text] in self?.commitPaste(text, generation: 0, verifyBoard: false) }) {
            return
        }
        super.pasteText(text)
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        dropURLs(from: sender) == nil ? [] : .copy
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = dropURLs(from: sender), !urls.isEmpty else { return false }
        dropHandler?(urls)
        return true
    }

    private func dropURLs(from sender: any NSDraggingInfo) -> [URL]? {
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])
        let urls = (objects as? [URL] ?? []).filter(\.isFileURL)
        return urls.isEmpty ? nil : urls
    }
}
