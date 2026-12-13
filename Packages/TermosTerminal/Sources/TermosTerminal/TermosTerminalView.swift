import AppKit
import SwiftTerm

/// Handles file drags over the terminal. A delegate takes precedence over `onDropURLs`.
@MainActor
public protocol TerminalDropDelegate: AnyObject {
    func terminalDragEntered(_ urls: [URL]) -> NSDragOperation
    func terminalDragUpdated(_ urls: [URL]) -> NSDragOperation
    func terminalDragExited()
    func terminalPerformDrop(_ urls: [URL]) -> Bool
}

@MainActor
protocol TerminalClipboard {
    func read() -> String?
    func write(_ text: String)
}

struct SystemClipboard: TerminalClipboard {
    func read() -> String? { NSPasteboard.general.string(forType: .string) }

    func write(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

final class TermosTerminalView: SwiftTerm.TerminalView {
    var pasteGate: ((String) -> Void)?
    var clipboard: any TerminalClipboard = SystemClipboard()
    /// Receives file URLs dropped on the terminal, in drop order.
    var dropHandler: (([URL]) -> Void)?
    weak var dropDelegate: (any TerminalDropDelegate)?
    /// Receives +1, -1, or 0 (reset) from the font size shortcuts.
    var fontSizeHandler: ((CGFloat) -> Void)?
    /// Fires when the view joins or leaves a window.
    var didMoveToWindowHandler: (() -> Void)?
    var visibilityChangedHandler: (() -> Void)?
    /// Fires on the main thread when the selection changes.
    var selectionChangedHandler: (() -> Void)?

    private var dropTypesRegistered = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        didMoveToWindowHandler?()
    }

    override func viewDidHide() {
        super.viewDidHide()
        visibilityChangedHandler?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityChangedHandler?()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if !dropTypesRegistered {
            dropTypesRegistered = true
            registerForDraggedTypes([.fileURL])
        }
    }

    // SwiftTerm 1.99.6 sends inherited pastes through TerminalDelegate on
    // the main thread. Keyboard input uses TerminalInputSender separately.
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        guard !Thread.isMainThread else { return }
        super.send(source: source, data: data)
    }

    nonisolated override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        Task { @MainActor [weak self] in self?.selectionChangedHandler?() }
    }

    override func paste(_ sender: Any) {
        guard let pasteGate, let text = clipboard.read() else { return }
        pasteGate(text)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let urls = dropURLs(from: sender) else { return [] }
        return dropDelegate?.terminalDragEntered(urls) ?? .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let urls = dropURLs(from: sender) else { return [] }
        return dropDelegate?.terminalDragUpdated(urls) ?? .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropDelegate?.terminalDragExited()
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = dropURLs(from: sender) else { return false }
        if let dropDelegate { return dropDelegate.terminalPerformDrop(urls) }
        dropHandler?(urls)
        return true
    }

    private func dropURLs(from sender: any NSDraggingInfo) -> [URL]? {
        let objects = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])
        let urls = (objects as? [URL] ?? []).filter(\.isFileURL)
        return urls.isEmpty ? nil : urls
    }
}
