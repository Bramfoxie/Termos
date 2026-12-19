import AppKit
import SwiftUI

/// Shows, hides and places the standard window buttons of one window.
///
/// The buttons stay the AppKit buttons in the AppKit title bar. A faded button ends hidden, not
/// transparent: AppKit refuses `performClose` and `performZoom` while the button has zero
/// opacity, and a hidden one keeps Close, Minimize and Zoom working from the menu and the
/// keyboard.
///
/// With a placement the buttons keep their AppKit spacing and are centered in that rectangle.
/// The theme frame puts them back in its own place whenever it tiles the title bar: on a
/// resize, and on every `isHidden` change of a button. Each such frame change is answered by
/// placing them again once AppKit returns; a move made inside its frame notification is lost.
@MainActor
@Observable
final class WindowButtonsVisibility {
    static let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
    static let fadeDuration: TimeInterval = 0.16
    /// The size of the three buttons as AppKit lays them out on macOS 26.
    static let standardGroupSize = CGSize(width: 60, height: 14)

    /// The size of the three buttons with the spacing AppKit gives them.
    private(set) var groupSize = WindowButtonsVisibility.standardGroupSize

    @ObservationIgnored fileprivate(set) weak var window: NSWindow?
    @ObservationIgnored private(set) var wantsShown = true
    /// In points from the top leading corner of the window.
    @ObservationIgnored private(set) var placement: CGRect?
    @ObservationIgnored private var appKitFrames: [NSWindow.ButtonType: CGRect] = [:]
    @ObservationIgnored private var isPlacing = false
    @ObservationIgnored private var placeScheduled = false
    @ObservationIgnored private var generation = 0

    /// Full screen moves the buttons into the system title bar, which the system shows and hides.
    var isShown: Bool { wantsShown || isFullScreen }

    private var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    func setShown(_ shown: Bool, animated: Bool) {
        update(shown: shown, placement: placement, animated: animated)
    }

    /// Places the buttons before it shows them, so they never appear in their old place.
    func update(shown: Bool, placement: CGRect?, animated: Bool) {
        self.placement = placement
        place()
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
            place()
            return
        }
        if shown {
            for button in buttons where button.isHidden {
                button.alphaValue = 0
                button.isHidden = false
            }
            place()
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
                self.place()
            }
        }
    }

    /// Moves the buttons to `placement`, or back to the place AppKit gave them. In full screen
    /// the system lays them out.
    func place() {
        guard let window, !isPlacing, !isFullScreen else { return }
        isPlacing = true
        defer { isPlacing = false }
        let buttons = Self.kinds.compactMap { kind in window.standardWindowButton(kind).map { (kind, $0) } }
        guard buttons.count == Self.kinds.count else { return }
        let targets = placement.flatMap { targetFrames(in: $0, window: window) }
        for (kind, button) in buttons {
            let target = targets?[kind] ?? appKitFrames[kind]
            if let target, button.frame.origin != target.origin {
                button.setFrameOrigin(target.origin)
            }
        }
    }

    /// The frames that center the AppKit group in `rect`, in the coordinates of the title bar.
    private func targetFrames(in rect: CGRect, window: NSWindow) -> [NSWindow.ButtonType: CGRect]? {
        guard let close = appKitFrames[.closeButton], let superview = window.standardWindowButton(.closeButton)?.superview else { return nil }
        let windowRect = CGRect(x: rect.minX, y: window.frame.height - rect.maxY, width: rect.width, height: rect.height)
        let box = superview.convert(windowRect, from: nil)
        let start = (box.midX - groupSize.width / 2).rounded()
        var targets: [NSWindow.ButtonType: CGRect] = [:]
        for (kind, frame) in appKitFrames {
            let origin = CGPoint(x: start + frame.minX - close.minX, y: (box.midY - frame.height / 2).rounded())
            targets[kind] = CGRect(origin: origin, size: frame.size)
        }
        return targets
    }

    /// A frame that AppKit set is its own layout: it becomes the place to return to, and the
    /// placement is applied again after AppKit has tiled all three buttons.
    private func buttonFrameChanged(_ kind: NSWindow.ButtonType) {
        guard !isPlacing, let button = window?.standardWindowButton(kind), !isFullScreen else { return }
        appKitFrames[kind] = button.frame
        measureGroup()
        guard !placeScheduled else { return }
        placeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.placeScheduled = false
                self?.place()
            }
        }
    }

    private func measureGroup() {
        guard let close = appKitFrames[.closeButton], let zoom = appKitFrames[.zoomButton] else { return }
        let size = CGSize(width: zoom.maxX - close.minX, height: appKitFrames.values.map(\.height).max() ?? close.height)
        if size != groupSize { groupSize = size }
    }

    fileprivate func attach(_ window: NSWindow?) -> [NSObjectProtocol] {
        guard self.window !== window else { return [] }
        self.window = window
        appKitFrames = [:]
        var observers: [NSObjectProtocol] = []
        for kind in Self.kinds {
            guard let button = window?.standardWindowButton(kind) else { continue }
            appKitFrames[kind] = button.frame
            button.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.buttonFrameChanged(kind) }
            })
        }
        measureGroup()
        place()
        apply(animated: false)
        return observers
    }

    /// Full screen hands the buttons to the system title bar; after it they are placed again.
    fileprivate func fullScreenChanged() {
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
            guard visibility.window !== window else { return }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = visibility.attach(window)
            guard let window else { return }
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.visibility.fullScreenChanged() }
                })
            }
        }
    }
}

/// Reports when the pointer enters or leaves its frame, without taking clicks.
///
/// A tracking area follows the geometry alone, so it keeps reporting while the pointer is
/// over the window buttons, which lie above the content view. A region that appears under
/// the pointer gets no entered event, so it reports where the pointer is once it has a size.
struct PointerRegion: NSViewRepresentable {
    var identifier: String
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> RegionView {
        let view = RegionView(onChange: onChange)
        view.identifier = NSUserInterfaceItemIdentifier(identifier)
        return view
    }

    func updateNSView(_ nsView: RegionView, context: Context) {
        nsView.onChange = onChange
    }

    final class RegionView: NSView {
        var onChange: (Bool) -> Void
        private var reportedStart = false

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

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportStart()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            reportStart()
        }

        private func reportStart() {
            guard !reportedStart, window != nil, !bounds.isEmpty else { return }
            reportedStart = true
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                self.onChange(self.bounds.contains(self.convert(window.mouseLocationOutsideOfEventStream, from: nil)))
            }
        }
    }
}
