import AppKit
import SwiftTerm

/// The SwiftTerm view a `TerminalSession` owns.
///
/// Adds three host hooks to the stock terminal: a paste gate for multiline
/// confirmation, a file drop reporter, and font size shortcuts. Selection,
/// copy, paste, and the find bar keep their standard behaviors.
public final class TermosTerminalView: SwiftTerm.TerminalView {
    /// Returns true when it takes over this paste; `commit` then runs the
    /// real paste after the user approves.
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
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        if let gate = pasteGate, gate(text, { [weak self] in self?.forcePaste() }) {
            return
        }
        super.paste(sender)
    }

    private func forcePaste() {
        super.paste(self)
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
