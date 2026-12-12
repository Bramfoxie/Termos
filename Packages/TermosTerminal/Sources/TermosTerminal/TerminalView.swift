import AppKit
import SwiftUI

/// Shows a `TerminalSession` in SwiftUI.
///
/// The session owns the underlying AppKit view, so this wrapper only hosts
/// it, keeps it focused, and applies its padding. Input, selection, copy,
/// paste, and the find bar keep their standard behaviors; the font size
/// shortcuts adjust the session appearance. File drops reach the app through
/// `TerminalSession.onDropURLs`.
public struct TerminalView: NSViewRepresentable {
    public var session: TerminalSession
    /// Takes keyboard focus when the view appears or updates, without
    /// stealing it from a subview that already holds it.
    public var wantsFocus: Bool

    public init(session: TerminalSession, wantsFocus: Bool = true) {
        self.session = session
        self.wantsFocus = wantsFocus
    }

    public func makeNSView(context: Context) -> NSView {
        let container = PaddedContainer()
        container.padding = session.appearance.padding
        let terminal = session.terminalView
        terminal.autoresizingMask = [.width, .height]
        container.addSubview(terminal)
        container.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        terminal.frame = container.bounds.inset(by: session.appearance.padding)
        context.coordinator.attach(to: terminal)
        session.setViewVisible(true)
        if wantsFocus {
            focus(terminal)
        }
        return container
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let container = nsView as? PaddedContainer else { return }
        let padding = session.appearance.padding
        if container.padding != padding {
            container.padding = padding
            container.needsLayout = true
        }
        if wantsFocus {
            focus(session.terminalView)
        }
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        MainActor.assumeIsolated {
            coordinator.detach()
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    private func focus(_ terminal: TermosTerminalView) {
        DispatchQueue.main.async {
            guard let window = terminal.window, window.isKeyWindow else { return }
            if let responder = window.firstResponder as? NSView,
               responder === terminal || responder.isDescendant(of: terminal) {
                return
            }
            window.makeFirstResponder(terminal)
        }
    }

    /// Installs the font size shortcut monitor while the view is hosted.
    @MainActor
    public final class Coordinator: NSObject {
        private weak var session: TerminalSession?
        private weak var terminal: TermosTerminalView?
        private var monitor: Any?

        init(session: TerminalSession) {
            self.session = session
        }

        func attach(to terminal: TermosTerminalView) {
            detach()
            self.terminal = terminal
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak terminal] event in
                guard let terminal,
                      let window = terminal.window,
                      event.window === window,
                      let responder = window.firstResponder as? NSView,
                      responder === terminal || responder.isDescendant(of: terminal),
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      let characters = event.characters,
                      characters.count == 1
                else {
                    return event
                }
                switch characters {
                case "+", "=":
                    terminal.fontSizeHandler?(1)
                    return nil
                case "-":
                    terminal.fontSizeHandler?(-1)
                    return nil
                case "0":
                    terminal.fontSizeHandler?(0)
                    return nil
                default:
                    return event
                }
            }
        }

        func detach() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            terminal = nil
            session?.setViewVisible(false)
        }
    }
}

private final class PaddedContainer: NSView {
    var padding: CGFloat = 0

    override func layout() {
        super.layout()
        if let terminal = subviews.first {
            terminal.frame = bounds.inset(by: padding)
        }
    }
}

private extension NSRect {
    func inset(by padding: CGFloat) -> NSRect {
        insetBy(dx: padding, dy: padding)
    }
}
