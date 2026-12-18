import AppKit
import SwiftUI

/// Shows a `TerminalSession` in SwiftUI.
///
/// The session owns the underlying AppKit view, so this wrapper only hosts
/// it, keeps it focused, and applies its padding. Input, selection, copy,
/// paste, and the find bar keep their standard behaviors; the font size
/// shortcuts adjust the session appearance. File drops reach the app through
/// `TerminalSession.dropDelegate`.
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
        let container = PaddedContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        bind(container, coordinator: context.coordinator)
        return container
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let container = nsView as? PaddedContainer else { return }
        bind(container, coordinator: context.coordinator)
    }

    func bind(_ container: PaddedContainer, coordinator: Coordinator) {
        guard !session.disposed else { return }
        let padding = session.appearance.padding
        if container.padding != padding {
            container.padding = padding
            container.needsLayout = true
        }
        let changed = container.hostedView !== session.terminalView
        if changed { host(session, in: container, coordinator: coordinator) }
        let activate = wantsFocus && (changed || !container.wantsFocus)
        container.wantsFocus = wantsFocus
        if activate { container.requestFocus(session.terminalView) }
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
        terminal.frame = container.bounds.inset(by: session.appearance.padding)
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

    /// Installs the font size shortcut monitor while the view is hosted.
    @MainActor
    public final class Coordinator: NSObject {
        fileprivate weak var session: TerminalSession?
        static let tabKeyCode: UInt16 = 48
        private weak var terminal: TermosTerminalView?
        private var monitor: Any?

        init(session: TerminalSession) {
            self.session = session
        }

        func attach(to terminal: TermosTerminalView, session: TerminalSession) {
            detach()
            self.terminal = terminal
            self.session = session
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = event.window,
                      window === self.terminal?.window, let responder = window.firstResponder as? NSView
                else { return event }
                return self.route(event, responder: responder) ? nil : event
            }
        }

        func route(_ event: NSEvent, responder: NSView) -> Bool {
            guard let terminal, !terminal.isHidden,
                  responder === terminal || responder.isDescendant(of: terminal),
                  !Self.isFindField(responder, terminal: terminal) else { return false }
            // Keypad keys also carry .numericPad, so only the held modifiers are compared.
            let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
            if event.keyCode == Self.tabKeyCode, flags.isEmpty { return session?.consumeTab() ?? false }
            if terminal.sendKeypadAsTyped(event) { return true }
            guard flags == .command || flags == [.command, .shift] else { return false }
            let keys = [event.characters, event.charactersIgnoringModifiers]
            if keys.contains("+") || keys.contains("=") {
                terminal.fontSizeHandler?(1)
            } else if flags == .command, keys.contains("-") {
                terminal.fontSizeHandler?(-1)
            } else if flags == .command, keys.contains("0") {
                terminal.fontSizeHandler?(0)
            } else {
                return false
            }
            return true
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

final class PaddedContainer: NSView {
    var padding: CGFloat = 0
    var wantsFocus = false
    var requestFocus: (TermosTerminalView) -> Void = { terminal in
        DispatchQueue.main.async { [weak terminal] in
            guard let terminal, let container = terminal.superview as? PaddedContainer,
                  container.wantsFocus, !terminal.isHidden,
                  let window = terminal.window, window.isKeyWindow else { return }
            if let responder = window.firstResponder as? NSView,
               responder === terminal || responder.isDescendant(of: terminal) { return }
            window.makeFirstResponder(terminal)
        }
    }
    var hostedView: NSView? {
        subviews.first
    }

    nonisolated(unsafe) private var keyObserver: (any NSObjectProtocol)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        guard let window else { return }
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.focusIfWanted() }
        }
        focusIfWanted()
    }

    deinit {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
    }

    func focusIfWanted() {
        guard wantsFocus, let terminal = hostedView as? TermosTerminalView else { return }
        requestFocus(terminal)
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
