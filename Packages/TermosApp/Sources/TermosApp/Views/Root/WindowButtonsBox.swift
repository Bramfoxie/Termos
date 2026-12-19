import AppKit
import SwiftUI
import TermosDesign

/// When the box with the window buttons covers the logo of the sidebar rail.
///
/// The pointer over the logo or keyboard focus on it shows the box. While the box is shown it
/// is the hover area, so the pointer can travel from the logo to the zoom button. Leaving the
/// box hides it after a delay; coming back within the delay keeps it. An open menu, such as the
/// tiling menu of the zoom button, keeps the box until the menu closes. Escape hides it at once.
struct WindowButtonsBoxState: Equatable {
    enum Event: Equatable {
        case pointerEnteredLogo
        case pointerEnteredBox
        case pointerExitedBox
        /// The leave delay with this number has run out.
        case leaveDelayElapsed(Int)
        case focusGained
        case focusLost
        case escape
        case menuOpened
        case menuClosed
        /// The rail went away or the window entered full screen.
        case reset
    }

    private(set) var isShown = false
    private(set) var isPointerInside = false
    private(set) var isFocused = false
    private(set) var isMenuOpen = false
    /// The number of the leave delay that is running.
    private(set) var pendingLeave: Int?
    private var leaveCount = 0

    /// Returns the number of a leave delay to start; it ends with `leaveDelayElapsed`.
    mutating func handle(_ event: Event) -> Int? {
        switch event {
        case .pointerEnteredLogo:
            isShown = true
            isPointerInside = true
            pendingLeave = nil
        case .pointerEnteredBox:
            guard isShown else { return nil }
            isPointerInside = true
            pendingLeave = nil
        case .pointerExitedBox:
            guard isShown else { return nil }
            isPointerInside = false
            return startLeaveIfIdle()
        case .leaveDelayElapsed(let number):
            guard pendingLeave == number else { return nil }
            pendingLeave = nil
            if !isPointerInside && !isFocused && !isMenuOpen { isShown = false }
        case .focusGained:
            isFocused = true
            isShown = true
            pendingLeave = nil
        case .focusLost:
            isFocused = false
            if isShown && !isPointerInside && !isMenuOpen {
                isShown = false
                pendingLeave = nil
            }
        case .escape:
            isShown = false
            isPointerInside = false
            isMenuOpen = false
            pendingLeave = nil
        case .menuOpened:
            guard isShown else { return nil }
            isMenuOpen = true
            pendingLeave = nil
        case .menuClosed:
            guard isMenuOpen else { return nil }
            isMenuOpen = false
            return startLeaveIfIdle()
        case .reset:
            self = WindowButtonsBoxState(leaveCount: leaveCount)
        }
        return nil
    }

    private init(leaveCount: Int) {
        self.leaveCount = leaveCount
    }

    init() {}

    private mutating func startLeaveIfIdle() -> Int? {
        guard isShown, !isPointerInside, !isFocused, !isMenuOpen else { return nil }
        leaveCount += 1
        pendingLeave = leaveCount
        return leaveCount
    }
}

/// Runs `WindowButtonsBoxState` for one window: times the leave delay and follows open menus.
@MainActor
@Observable
final class WindowButtonsBox {
    static let leaveDelay: Duration = .milliseconds(250)

    private(set) var state = WindowButtonsBoxState()
    var isShown: Bool { state.isShown }

    /// Asked with `menuUnderPointer` when the leave delay runs out. A pointer that comes back
    /// while a menu tracks the mouse produces no entered event.
    @ObservationIgnored var pointerInBox: @MainActor () -> Bool = { false }
    @ObservationIgnored private let leaveDelay: Duration
    @ObservationIgnored private let menuUnderPointer: @MainActor () -> Bool
    @ObservationIgnored private var leaveTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// `menuUnderPointer` is asked when the leave delay runs out; while it is true the box
    /// stays. It covers menus that post no tracking notification.
    init(leaveDelay: Duration = WindowButtonsBox.leaveDelay, menuUnderPointer: @escaping @MainActor () -> Bool = WindowButtonsBox.appMenuUnderPointer) {
        self.leaveDelay = leaveDelay
        self.menuUnderPointer = menuUnderPointer
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(.menuOpened) }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(.menuClosed) }
            },
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func send(_ event: WindowButtonsBoxState.Event) {
        var next = state
        let leave = next.handle(event)
        if next != state { state = next }
        if let leave {
            startLeaveDelay(leave)
        } else if state.pendingLeave == nil {
            leaveTask?.cancel()
            leaveTask = nil
        }
    }

    private func startLeaveDelay(_ number: Int) {
        leaveTask?.cancel()
        leaveTask = Task { [weak self, leaveDelay] in
            repeat {
                try? await Task.sleep(for: leaveDelay)
                if Task.isCancelled { return }
            } while self?.holdsOpen == true
            self?.send(.leaveDelayElapsed(number))
        }
    }

    private var holdsOpen: Bool { menuUnderPointer() || pointerInBox() }

    /// True while a menu or pop-up window of the app lies under the pointer.
    static func appMenuUnderPointer() -> Bool {
        let location = NSEvent.mouseLocation
        return NSApplication.shared.windows.contains {
            $0.isVisible && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue && $0.frame.contains(location)
        }
    }
}

/// The framed box that holds the window buttons over the rail logo. It is anchored to the top
/// leading corner of the rail, as tall as the logo row, and wide enough for the buttons with
/// the same padding on every side, so it reaches past the rail over the top bar.
struct WindowButtonsBoxView: View {
    static let regionIdentifier = "termos.windowButtonsBox"

    let box: WindowButtonsBox
    let size: CGSize

    /// The box for a button group of `group`, in points from the top leading window corner.
    static func frame(for group: CGSize) -> CGRect {
        let height = PrismWindowLayout.railWidth
        let padding = (height - group.height) / 2
        return CGRect(x: PrismWindowLayout.gap, y: PrismWindowLayout.gap, width: group.width + 2 * padding, height: height)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PrismRadius.windowPanel, style: .continuous)
        BarDragArea()
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .prismGlass(in: shape, level: .bright, shadow: .float)
            .overlay(shape.strokeBorder(PrismColorToken.controlOutline, lineWidth: 1).allowsHitTesting(false))
            .prismFocusRing(box.state.isFocused, in: shape)
            .contentShape(shape)
            .background {
                PointerRegion(identifier: Self.regionIdentifier) { inside in
                    box.send(inside ? .pointerEnteredBox : .pointerExitedBox)
                }
            }
            .accessibilityHidden(true)
    }
}
