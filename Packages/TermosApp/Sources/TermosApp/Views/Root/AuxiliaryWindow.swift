import AppKit
import SwiftUI

/// Keeps an auxiliary window, such as Settings, on the Space of the main window that opens it.
///
/// AppKit shows a reopened window on the Space it was last on and switches the user there.
/// With `.moveToActiveSpace` the window comes to the current Space instead. Each time it is
/// shown after it was closed or left on another Space, it is centered on the frontmost main
/// window of the current Space.
@MainActor
final class AuxiliaryWindowPlacer {
    /// When the window has to be placed again.
    struct Placement: Equatable {
        private(set) var isDue = true

        mutating func windowClosed() { isDue = true }

        mutating func activeSpaceChanged(windowIsOnActiveSpace: Bool) {
            if !windowIsOnActiveSpace { isDue = true }
        }

        /// Whether the window that just became key has to be placed. Clears the request.
        mutating func windowBecameKey() -> Bool {
            defer { isDue = false }
            return isDue
        }
    }

    private(set) weak var window: NSWindow?
    private var placement = Placement()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private let anchor: @MainActor (NSWindow) -> NSWindow?

    /// `anchor` returns the window to center on, given the auxiliary window.
    init(anchor: @escaping @MainActor (NSWindow) -> NSWindow? = AuxiliaryWindowPlacer.frontmostMainWindow(excluding:)) {
        self.anchor = anchor
    }

    func attach(_ window: NSWindow, notifications: NotificationCenter = .default,
                workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        guard self.window !== window else { return }
        detach()
        self.window = window
        placement = Placement()
        Self.configure(window)
        observe(NSWindow.didBecomeKeyNotification, of: window, in: notifications) { $0.windowBecameKey() }
        observe(NSWindow.willCloseNotification, of: window, in: notifications) { $0.windowClosed() }
        observe(NSWorkspace.activeSpaceDidChangeNotification, of: nil, in: workspace) { $0.activeSpaceChanged() }
        if window.isKeyWindow { windowBecameKey() }
    }

    static func configure(_ window: NSWindow) {
        window.collectionBehavior.remove(.canJoinAllSpaces)
        window.collectionBehavior.insert(.moveToActiveSpace)
        // The Settings scene ignores `windowToolbarStyle` and shows its toolbar as a second row.
        window.toolbarStyle = .unified
    }

    /// The origin that centers a window of `size` on `anchor`, kept inside `visible`.
    static func origin(for size: CGSize, centeredOn anchor: CGRect, within visible: CGRect) -> CGPoint {
        var x = anchor.midX - size.width / 2
        var y = anchor.midY - size.height / 2
        x = min(max(x, visible.minX), max(visible.maxX - size.width, visible.minX))
        y = min(max(y, visible.minY), max(visible.maxY - size.height, visible.minY))
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    /// The frontmost visible main window on the current Space, other than `window`.
    static func frontmostMainWindow(excluding window: NSWindow) -> NSWindow? {
        NSApp.orderedWindows.first {
            $0 !== window && $0.isVisible && $0.isOnActiveSpace && $0.canBecomeMain && !($0 is NSPanel)
        }
    }

    private func windowBecameKey() {
        guard let window, placement.windowBecameKey(), let anchor = anchor(window) else { return }
        let visible = anchor.screen?.visibleFrame ?? window.screen?.visibleFrame ?? anchor.frame
        window.setFrameOrigin(Self.origin(for: window.frame.size, centeredOn: anchor.frame, within: visible))
    }

    private func windowClosed() {
        placement.windowClosed()
    }

    private func activeSpaceChanged() {
        guard let window, window.isVisible else { return }
        placement.activeSpaceChanged(windowIsOnActiveSpace: window.isOnActiveSpace)
    }

    private func observe(
        _ name: Notification.Name, of object: NSWindow?, in center: NotificationCenter,
        _ handler: @escaping @MainActor (AuxiliaryWindowPlacer) -> Void
    ) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        }
        observers.append((center, token))
    }

    private func detach() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    isolated deinit {
        detach()
    }
}

/// Hands the hosting window to `placer` once the view is in a window.
struct AuxiliaryWindowReader: NSViewRepresentable {
    let placer: AuxiliaryWindowPlacer

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(placer: placer)
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        let placer: AuxiliaryWindowPlacer

        init(placer: AuxiliaryWindowPlacer) {
            self.placer = placer
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { placer.attach(window) }
        }
    }
}
