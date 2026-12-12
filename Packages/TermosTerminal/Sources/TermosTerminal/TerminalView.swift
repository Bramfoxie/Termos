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
        host(session, in: container, coordinator: context.coordinator)
        if wantsFocus {
            focus(session.terminalView)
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
        // SwiftUI reuses this wrapper for another session when tabs switch.
        // Without a rebind the old shell stays mounted and keeps the
        // keyboard, so input lands in the wrong session. Swap the hosted
        // view and the coordinator binding on identity change, and focus
        // only then: unrelated updates must not steal the field focus.
        if container.hostedSession != ObjectIdentifier(session) {
            host(session, in: container, coordinator: context.coordinator)
            if wantsFocus {
                focus(session.terminalView)
            }
        }
    }

    /// Hosts `session`'s view in `container`, detaching whatever the
    /// wrapper showed before. Marks the incoming session visible and the
    /// outgoing one hidden so badges track the right tab.
    @MainActor
    private func host(_ session: TerminalSession, in container: PaddedContainer, coordinator: Coordinator) {
        if let previous = coordinator.session, previous !== session {
            previous.setViewVisible(false)
        }
        if let old = container.hostedView, old !== session.terminalView {
            old.removeFromSuperview()
        }
        let terminal = session.terminalView
        terminal.autoresizingMask = [.width, .height]
        if terminal.superview !== container {
            container.addSubview(terminal)
        }
        container.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        terminal.frame = container.bounds.inset(by: session.appearance.padding)
        container.hostedSession = ObjectIdentifier(session)
        coordinator.attach(to: terminal, session: session)
        session.setViewVisible(true)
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
        fileprivate weak var session: TerminalSession?
        private weak var terminal: TermosTerminalView?
        private var monitor: Any?

        init(session: TerminalSession) {
            self.session = session
        }

        func attach(to terminal: TermosTerminalView, session: TerminalSession) {
            detach()
            self.terminal = terminal
            self.session = session
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak terminal] event in
                guard let terminal,
                      let window = terminal.window,
                      event.window === window,
                      let responder = window.firstResponder as? NSView,
                      responder === terminal || responder.isDescendant(of: terminal),
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      !Self.isFindField(responder, terminal: terminal)
                else {
                    return event
                }
                // Command-Shift-= types "+" on US keyboards; the command
                // characters may report either, with or without Shift.
                let keys = [event.characters, event.charactersIgnoringModifiers].compactMap { $0 }
                guard keys.contains("+") || keys.contains("=") || keys.contains("-") || keys.contains("0") else {
                    return event
                }
                switch event.characters {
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
                    // Shifted variant: the unmodified key names the action.
                    if keys.contains("+") || keys.contains("=") {
                        terminal.fontSizeHandler?(1)
                        return nil
                    }
                    return event
                }
            }
        }

        /// Whether `responder` is a text field inside the terminal (the find
        /// bar), where zoom shortcuts must not fire.
        private static func isFindField(_ responder: NSView, terminal: TermosTerminalView) -> Bool {
            guard responder !== terminal else { return false }
            return responder is NSTextInputClient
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
    /// Identity of the session currently hosted, for rebind detection.
    var hostedSession: ObjectIdentifier?
    var hostedView: NSView? {
        subviews.first
    }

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
