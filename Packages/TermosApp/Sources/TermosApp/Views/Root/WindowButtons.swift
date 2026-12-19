import AppKit
import SwiftUI

/// Fades the standard window buttons of one window in and out.
///
/// The buttons stay the AppKit buttons in the place AppKit gives them. A faded button ends
/// hidden, not transparent: AppKit refuses `performClose` and `performZoom` while the button
/// has zero opacity, and a hidden one keeps Close, Minimize and Zoom working from the menu and
/// the keyboard. A pointer over the buttons is always over the region that shows them.
@MainActor
final class WindowButtonsVisibility {
    static let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    static let fadeDuration: TimeInterval = 0.16

    fileprivate(set) weak var window: NSWindow?
    private(set) var wantsShown = true
    private var generation = 0

    /// Full screen moves the buttons into the system title bar, which the system shows and hides.
    var isShown: Bool { wantsShown || (window?.styleMask.contains(.fullScreen) ?? false) }

    func setShown(_ shown: Bool, animated: Bool) {
        wantsShown = shown
        apply(animated: animated)
    }

    func apply(animated: Bool) {
        guard let window else { return }
        let shown = isShown
        let buttons = Self.kinds.compactMap { window.standardWindowButton($0) }
        generation += 1
        let current = generation
        guard animated else {
            for button in buttons {
                button.alphaValue = 1
                button.isHidden = !shown
            }
            return
        }
        if shown {
            for button in buttons where button.isHidden {
                button.alphaValue = 0
                button.isHidden = false
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            buttons.forEach { $0.animator().alphaValue = shown ? 1 : 0 }
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == current, !shown, let window = self.window else { return }
                for kind in Self.kinds {
                    window.standardWindowButton(kind)?.isHidden = true
                    window.standardWindowButton(kind)?.alphaValue = 1
                }
            }
        }
    }

    fileprivate func attach(_ window: NSWindow?) {
        guard self.window !== window else { return }
        self.window = window
        apply(animated: false)
    }
}

/// Hands its window to `visibility` and keeps the buttons in step with full screen changes.
struct WindowButtonsReader: NSViewRepresentable {
    let visibility: WindowButtonsVisibility

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(visibility: visibility)
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        let visibility: WindowButtonsVisibility
        private var observers: [NSObjectProtocol] = []

        init(visibility: WindowButtonsVisibility) {
            self.visibility = visibility
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            visibility.attach(window)
            guard let window else { return }
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.visibility.apply(animated: false) }
                })
            }
        }
    }
}

/// Reports when the pointer enters or leaves its frame, without taking clicks.
///
/// A tracking area follows the geometry alone, so it keeps reporting while the pointer is
/// over the window buttons, which lie above the content view.
struct PointerRegion: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> RegionView {
        RegionView(onChange: onChange)
    }

    func updateNSView(_ nsView: RegionView, context: Context) {
        nsView.onChange = onChange
    }

    final class RegionView: NSView {
        var onChange: (Bool) -> Void

        init(onChange: @escaping (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func mouseEntered(with event: NSEvent) { onChange(true) }

        override func mouseExited(with event: NSEvent) { onChange(false) }
    }
}
