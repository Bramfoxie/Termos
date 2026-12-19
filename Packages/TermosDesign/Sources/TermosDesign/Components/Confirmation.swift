import AppKit
import SwiftUI

/// A question that stops the user before an action runs: a title, an optional message and
/// detail list, one or more actions, and an optional cancel.
public struct PrismConfirmationCard: View {
    public struct Action {
        public enum Role: Sendable {
            case primary
            case destructive
            case secondary
        }

        var title: String
        var role: Role
        var handler: () -> Void

        public init(_ title: String, role: Role = .primary, handler: @escaping () -> Void) {
            self.title = title
            self.role = role
            self.handler = handler
        }
    }

    var title: String
    var message: String?
    var details: [String]
    var actions: [Action]
    var cancelTitle: String?
    var onCancel: (() -> Void)?

    /// The button that Return presses and that takes focus when the card appears: Cancel when
    /// an action is destructive, otherwise the first action.
    enum FocusKind: Hashable, Sendable {
        case cancel
        case action(Int)
    }

    @FocusState private var focused: FocusKind?

    var safeIndex: Int {
        if actions.isEmpty { return -1 }
        if actions.contains(where: { $0.role == .destructive }), cancelTitle != nil { return -1 }
        return actions.firstIndex { $0.role != .destructive } ?? 0
    }

    public init(
        title: String,
        message: String? = nil,
        details: [String] = [],
        actions: [Action],
        cancelTitle: String? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.details = details
        self.actions = actions
        self.cancelTitle = cancelTitle
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(PrismColorToken.inkPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let message {
                Text(verbatim: message)
                    .font(PrismTextStyle.callout.font)
                    .lineSpacing(2)
                    .foregroundStyle(PrismColorToken.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            if !details.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                        Text(verbatim: detail)
                            .font(PrismTextStyle.body.font)
                            .foregroundStyle(PrismColorToken.inkPrimary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background {
                    let shape = RoundedRectangle(cornerRadius: PrismRadius.group, style: .continuous)
                    shape.fill(PrismColorToken.field).overlay(shape.strokeBorder(PrismColorToken.hairline, lineWidth: 0.5))
                }
                .padding(.top, 14)
            }
            HStack(spacing: PrismSpacing.s8) {
                if let cancelTitle {
                    Button { onCancel?() } label: { Text(verbatim: cancelTitle) }
                        .buttonStyle(.prism(.secondary, size: .large))
                        .focused($focused, equals: FocusKind.cancel)
                        .keyboardShortcut(.cancelAction)
                        .modifier(SafeShortcut(isSafe: safeIndex == -1))
                }
                Spacer(minLength: PrismSpacing.s8)
                ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                    actionButton(action, index: index)
                }
            }
            .padding(.top, 18)
        }
        .padding(22)
        .frame(width: 420)
        .prismGlass(in: RoundedRectangle(cornerRadius: PrismRadius.alert, style: .continuous), level: .sheet, shadow: .float)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(.isModal)
        .onAppear { focused = safeIndex == -1 ? .cancel : .action(safeIndex) }
    }

    @ViewBuilder private func actionButton(_ action: Action, index: Int) -> some View {
        let isSafe = safeIndex == index
        let button = Button(action: action.handler) { Text(verbatim: action.title) }
            .focused($focused, equals: FocusKind.action(index))
        switch action.role {
        case .primary:
            button.buttonStyle(.prism(.primary, size: .large))
                .modifier(SafeShortcut(isSafe: isSafe))
                .modifier(EscapeShortcut(isSafe: cancelTitle == nil && isSafe))
        case .destructive:
            button.buttonStyle(.prism(.destructiveProminent, size: .large))
                .modifier(SafeShortcut(isSafe: isSafe))
                .modifier(EscapeShortcut(isSafe: cancelTitle == nil && isSafe))
        case .secondary:
            button.buttonStyle(.prism(.secondary, size: .large))
                .modifier(SafeShortcut(isSafe: isSafe))
                .modifier(EscapeShortcut(isSafe: cancelTitle == nil && isSafe))
        }
    }
}

private struct SafeShortcut: ViewModifier {
    var isSafe: Bool

    func body(content: Content) -> some View {
        if isSafe {
            content.keyboardShortcut(.defaultAction)
        } else {
            content
        }
    }
}

private struct EscapeShortcut: ViewModifier {
    var isSafe: Bool

    func body(content: Content) -> some View {
        if isSafe {
            content.keyboardShortcut(.cancelAction)
        } else {
            content
        }
    }
}

extension View {
    /// Shows a Prism confirmation in a child window over the whole window while `isPresented`
    /// holds, so the title bar dims with the content and toolbar controls cannot be used.
    /// Focus starts on the safe button; Return presses it and Escape cancels.
    public func prismConfirmation(
        isPresented: Binding<Bool>,
        title: String,
        message: String? = nil,
        details: [String] = [],
        actions: [PrismConfirmationCard.Action],
        cancelTitle: String? = nil,
        onCancel: (() -> Void)? = nil
    ) -> some View {
        modifier(PrismConfirmationModifier(
            isPresented: isPresented, title: title, message: message, details: details,
            actions: actions, cancelTitle: cancelTitle, onCancel: onCancel
        ))
    }
}

private struct PrismConfirmationModifier: ViewModifier {
    var isPresented: Binding<Bool>
    var title: String
    var message: String?
    var details: [String]
    var actions: [PrismConfirmationCard.Action]
    var cancelTitle: String?
    var onCancel: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.prismAccent) private var accent
    @Environment(\.prismSystemAccent) private var systemAccent
    @Environment(\.prismReduceTransparencyOverride) private var reduceTransparencyOverride
    @Environment(\.prismIncreasedContrastOverride) private var increasedContrastOverride

    func body(content: Content) -> some View {
        content.background {
            PrismConfirmationPresenterView(
                isPresented: isPresented.wrappedValue,
                windowTitle: title,
                cancelAction: { onCancel?(); dismiss() }
            ) {
                PrismConfirmationWindowRoot(
                    card: PrismConfirmationCard(
                        title: title, message: message, details: details,
                        actions: actions.map { action in PrismConfirmationCard.Action(action.title, role: action.role) { action.handler(); dismiss() } },
                        cancelTitle: cancelTitle
                    ) { onCancel?(); dismiss() },
                    colorScheme: colorScheme,
                    accent: accent,
                    systemAccent: systemAccent,
                    reduceTransparencyOverride: reduceTransparencyOverride,
                    increasedContrastOverride: increasedContrastOverride
                )
            }
            .frame(width: 0, height: 0)
        }
    }

    private func dismiss() {
        isPresented.wrappedValue = false
    }
}

/// A borderless window answers false to `canBecomeKey`, which keeps Return, Escape and
/// VoiceOver out. This one takes key focus but never main-window status.
final class PrismConfirmationWindow: NSWindow {
    enum KeyAction: Sendable {
        /// Let the event continue to the host window and the main menu.
        case pass
        /// Consume the event without acting: Cmd-W and Cmd-M stay inert while a
        /// confirmation is open, so the host cannot close or miniaturize under it.
        case swallow
        /// Cmd-Q: cancel the confirmation, then let the event reach the quit flow.
        case quit
    }

    /// Decides what a command-key event does while the card is key. Key codes, not
    /// characters, so the result does not depend on the keyboard layout.
    static func keyAction(keyCode: UInt16, command: Bool) -> KeyAction {
        guard command else { return .pass }
        switch keyCode {
        case 13, 46: return .swallow
        case 12: return .quit
        default: return .pass
        }
    }

    var quitKeyHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        switch Self.keyAction(keyCode: event.keyCode, command: event.modifierFlags.contains(.command)) {
        case .pass:
            return super.performKeyEquivalent(with: event)
        case .swallow:
            return true
        case .quit:
            return quitKeyHandler?(event) ?? false
        }
    }
}

struct PrismConfirmationWindowRoot: View {
    var card: PrismConfirmationCard
    var colorScheme: ColorScheme
    var accent: PrismAccent
    var systemAccent: PrismRGBA?
    var reduceTransparencyOverride: Bool?
    var increasedContrastOverride: Bool?

    @State private var shown = false

    var body: some View {
        ZStack {
            Rectangle().fill(PrismColorToken.scrim)
                .accessibilityHidden(true)
            card
        }
        .clipShape(RoundedRectangle(cornerRadius: PrismRadius.window, style: .continuous))
        .opacity(shown ? 1 : 0)
        .animation(.smooth(duration: 0.18), value: shown)
        .onAppear { shown = true }
        .environment(\.colorScheme, colorScheme)
        .environment(\.prismAccent, accent)
        .environment(\.prismSystemAccent, systemAccent)
        .environment(\.prismReduceTransparencyOverride, reduceTransparencyOverride)
        .environment(\.prismIncreasedContrastOverride, increasedContrastOverride)
    }
}

struct PrismConfirmationPresenterView<Root: View>: NSViewRepresentable {
    var isPresented: Bool
    var windowTitle: String
    var cancelAction: (() -> Void)?
    @ViewBuilder var root: () -> Root

    func makeNSView(context: Context) -> PresenterView {
        let view = PresenterView(frame: .zero)
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: PresenterView, context: Context) {
        context.coordinator.update(view: nsView, isPresented: isPresented, windowTitle: windowTitle, cancelAction: cancelAction, root: root())
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ nsView: PresenterView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class PresenterView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.sync()
        }
    }

    @MainActor final class Coordinator {
        private var child: NSWindow?
        private var hostingView: NSHostingView<AnyView>?
        private var hostWindow: NSWindow?
        private var previousKey: NSWindow?
        private weak var previousFirstResponder: NSView?
        private var observers: [NSObjectProtocol] = []

        var cancelAction: (() -> Void)?

        func update<ContentView: View>(view: NSView, isPresented: Bool, windowTitle: String, cancelAction: (() -> Void)?, root: ContentView) {
            self.cancelAction = cancelAction
            guard let host = view.window else { return }
            track(host)
            if isPresented {
                if child == nil {
                    install(root: root, host: host, windowTitle: windowTitle)
                } else {
                    // Closures, appearance and language can change while the card is up.
                    hostingView?.rootView = AnyView(root)
                    child?.title = windowTitle
                }
                sync()
            } else if child != nil {
                remove(restoreKey: true)
            }
        }

        func sync() {
            guard let child, let hostWindow else { return }
            child.setFrame(hostWindow.frame, display: true)
        }

        /// Cmd-Q with the card open cancels the card, then re-dispatches the event so the
        /// host window and the main menu run the normal quit flow, quit card included.
        func cancelForQuit(_ event: NSEvent) -> Bool {
            guard child != nil else { return false }
            cancelAction?()
            remove(restoreKey: true)
            if hostWindow != nil {
                NSApp.sendEvent(event)
            }
            return true
        }

        func teardown() {
            remove(restoreKey: false)
            stopObserving()
            hostWindow = nil
        }

        private func track(_ host: NSWindow) {
            guard hostWindow !== host else { return }
            stopObserving()
            remove(restoreKey: false)
            hostWindow = host
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.didResizeNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sync() }
                },
                center.addObserver(forName: NSWindow.didMoveNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sync() }
                },
                center.addObserver(forName: NSWindow.willCloseNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.remove(restoreKey: false) }
                },
                center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.child?.orderOut(nil) }
                },
                center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let child = self.child else { return }
                        self.sync()
                        child.orderFront(nil)
                    }
                },
                center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sync() }
                },
                center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: host, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sync() }
                },
            ]
        }

        private func stopObserving() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }

        private func install<ContentView: View>(root: ContentView, host: NSWindow, windowTitle: String) {
            remove(restoreKey: false)
            let hosting = NSHostingView(rootView: AnyView(root))
            hosting.frame = CGRect(origin: .zero, size: host.frame.size)
            let window = PrismConfirmationWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.appearance = host.appearance
            window.title = windowTitle
            window.contentView = hosting
            window.isReleasedWhenClosed = false
            previousKey = NSApp.keyWindow
            previousFirstResponder = host.firstResponder as? NSView
            window.setAccessibilityLabel(windowTitle)
            window.quitKeyHandler = { [weak self] event in
                MainActor.assumeIsolated { self?.cancelForQuit(event) ?? false }
            }
            host.addChildWindow(window, ordered: .above)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(hosting)
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [.announcement: windowTitle, .priority: NSAccessibilityPriorityLevel.high.rawValue]
            )
            child = window
            hostingView = hosting
        }

        private func remove(restoreKey: Bool) {
            guard let child else { return }
            (child as? PrismConfirmationWindow)?.quitKeyHandler = nil
            if let hostWindow { hostWindow.removeChildWindow(child) }
            child.close()
            self.child = nil
            hostingView = nil
            if restoreKey {
                (previousKey ?? hostWindow)?.makeKey()
                if let previousFirstResponder, previousFirstResponder.window === hostWindow {
                    hostWindow?.makeFirstResponder(previousFirstResponder)
                }
            }
            previousKey = nil
            previousFirstResponder = nil
        }
    }
}
