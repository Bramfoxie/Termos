import AppKit
import SwiftUI
import TermosDesign
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

final class OffscreenTestWindow: NSWindow {
    private(set) var dragRequests = 0
    private(set) var zoomRequests = 0

    override func performDrag(with event: NSEvent) {
        dragRequests += 1
    }

    override func performZoom(_ sender: Any?) {
        zoomRequests += 1
    }

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {}

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

#if DEBUG
@MainActor
private final class TopBarObservation {
    var parts: [TopBarPartFrame] = []
}
#endif

/// A window as the app shows it: full size content under a transparent title bar.
@MainActor
final class TitleBarWindow {
    let window: OffscreenTestWindow
    let host: NSView

    /// The main window, with the unified toolbar its scene asks for.
    convenience init(model: WindowModel, buttonsBox: WindowButtonsBox = WindowButtonsBox()) {
        self.init(MainWindow(model: model, buttonsBox: buttonsBox), size: CGSize(width: 1280, height: 820)) { $0.toolbarStyle = .unified }
    }

    /// The settings window, set up as the app sets it up.
    convenience init(settings environment: AppEnvironment) {
        self.init(SettingsWindow(environment: environment), size: CGSize(width: 940, height: 680), configure: AuxiliaryWindowPlacer.configure)
    }

    init(
        _ root: some View, size: CGSize, localizer: Localizer = Localizer(language: .english),
        configure: (NSWindow) -> Void
    ) {
        window = OffscreenTestWindow(
            contentRect: CGRect(origin: CGPoint(x: -30000, y: -30000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.titlebarAppearsTransparent = true
        configure(window)
        let hosting = NSHostingView(rootView: root.environment(\.localizer, localizer))
        hosting.sceneBridgingOptions = [.toolbars, .title]
        window.contentView = hosting
        host = hosting
        window.orderFrontRegardless()
        window.makeKey()
        window.setFrameOrigin(CGPoint(x: -30000, y: -30000))
    }

    func settle() async {
        for _ in 0..<40 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        window.layoutIfNeeded()
        #expect(window.alphaValue == 0 && window.ignoresMouseEvents)
    }

    /// The view that gets a click at `point`, in points from the top leading window corner.
    func hitView(at point: CGPoint) -> NSView? {
        host.superview?.hitTest(CGPoint(x: point.x, y: window.frame.height - point.y))
    }

    /// The horizontal span of the first toolbar item along `points`.
    func firstToolbarItemSpan(in points: [CGPoint]) -> ClosedRange<CGFloat>? {
        guard let start = points.firstIndex(where: isToolbarItem) else { return nil }
        let end = points[start...].firstIndex { !isToolbarItem($0) } ?? points.endIndex
        return points[start].x...points[end - 1].x
    }

    /// Whether a click at `point` reaches the SwiftUI view of a toolbar item, instead of the
    /// window content, the title bar or an empty part of the toolbar.
    ///
    /// AppKit has no public type for a toolbar item's hosting view, so its name is matched.
    private func isToolbarItem(_ point: CGPoint) -> Bool {
        guard let view = hitView(at: point), !view.isDescendant(of: host) else { return false }
        return String(describing: type(of: view)).contains("HostingView")
    }

    func reachesContent(at point: CGPoint) -> Bool {
        hitView(at: point)?.isDescendant(of: host) ?? false
    }

    /// Delivers a mouse down and up at `point` through the window, as a click would arrive.
    func click(at point: CGPoint) async {
        window.sendEvent(mouseEvent(.leftMouseDown, at: point))
        window.sendEvent(mouseEvent(.leftMouseUp, at: point))
        await settle()
    }

    func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, count: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: CGPoint(x: point.x, y: window.frame.height - point.y),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
        )!
    }

    /// The frame of a window button, in points from the top leading window corner.
    func buttonFrame(_ kind: NSWindow.ButtonType) -> CGRect? {
        guard let button = window.standardWindowButton(kind), let superview = button.superview else { return nil }
        let frame = superview.convert(button.frame, to: nil)
        return CGRect(x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Whether each window button can be seen: not hidden and opaque.
    func buttonsShown() -> [Bool] {
        WindowButtonsVisibility.kinds.map {
            guard let button = window.standardWindowButton($0) else { return false }
            return !button.isHidden && button.alphaValue == 1
        }
    }

    /// Whether each window button is hidden through `isHidden`.
    func buttonsHidden() -> [Bool] {
        WindowButtonsVisibility.kinds.map { window.standardWindowButton($0)?.isHidden ?? false }
    }

    /// The pointer region with `identifier`, such as the rail logo or the window button box.
    func region(_ identifier: String) -> PointerRegion.RegionView? {
        func find(_ view: NSView) -> PointerRegion.RegionView? {
            if let region = view as? PointerRegion.RegionView, region.identifier?.rawValue == identifier { return region }
            for subview in view.subviews { if let found = find(subview) { return found } }
            return nil
        }
        return find(host)
    }

    /// The frame of `view`, in points from the top leading window corner.
    func frame(of view: NSView) -> CGRect {
        let frame = view.convert(view.bounds, to: nil)
        return CGRect(x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

@MainActor
@Suite("Title bar hit testing", .serialized, .removesDefaultsSuites)
struct TitleBarHitTests {
    @Test func windowButtonsSitInTheSidebarHeaderRow() async throws {
        let environment = try await makeEnvironment()
        let model = WindowModel(environment: environment)
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()
        #expect(model.showsSidebar)
        try checkWindowButtons(in: window)
        #expect(window.buttonsShown() == [true, true, true])
    }

    @Test func theRailShowsTheWindowButtonsInABoxOverItsLogo() async throws {
        let environment = try await makeEnvironment()
        let model = WindowModel(environment: environment)
        let box = WindowButtonsBox(leaveDelay: .seconds(2), menuUnderPointer: { false })
        let window = TitleBarWindow(model: model, buttonsBox: box)
        defer { window.close() }
        await window.settle()
        let expanded = try #require(window.buttonFrame(.closeButton))
        let height = window.window.frame.height
        // Collapse sidebar is the last row of the sidebar.
        await window.click(at: CGPoint(x: PrismWindowLayout.gap + 60, y: height - PrismWindowLayout.gap - 26))
        try #require(!model.showsSidebar, "Collapse sidebar hides the sidebar")
        await window.settle()
        #expect(window.buttonsShown() == [false, false, false])
        #expect(window.buttonsHidden() == [true, true, true])
        #expect(window.region(WindowButtonsBoxView.regionIdentifier) == nil)

        // The logo tile is centered on the rail, as far from its top as from its sides.
        let logo = window.frame(of: try #require(window.region(SidebarRail.logoRegionIdentifier), "No pointer region over the logo"))
        let inset = PrismWindowLayout.railLogoInset
        #expect(logo.size == CGSize(width: PrismWindowLayout.railLogo, height: PrismWindowLayout.railLogo))
        #expect(logo.minX - PrismWindowLayout.gap == inset && logo.minY - PrismWindowLayout.gap == inset)
        #expect(logo.midX == PrismWindowLayout.gap + SidebarRail.width / 2)

        let logoRegion = try #require(window.region(SidebarRail.logoRegionIdentifier))
        logoRegion.mouseEntered(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: logo.midX, y: logo.midY)))
        await window.settle()
        let boxRegion = try #require(window.region(WindowButtonsBoxView.regionIdentifier), "The box shows over the logo")
        boxRegion.mouseEntered(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: logo.midX, y: logo.midY)))
        await window.settle()
        #expect(box.isShown)
        #expect(window.buttonsShown() == [true, true, true])
        try checkButtonsCentered(in: window, box: window.frame(of: boxRegion))

        // The title bar lays the buttons out again on a resize; they return to the box.
        window.window.setContentSize(CGSize(width: 1200, height: 800))
        await window.settle()
        try checkButtonsCentered(in: window, box: window.frame(of: boxRegion))

        // Leaving the box hides it only after the delay.
        boxRegion.mouseExited(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: 600, y: 400)))
        #expect(box.isShown)
        boxRegion.mouseEntered(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: logo.midX, y: logo.midY)))
        try await Task.sleep(for: .milliseconds(2500))
        #expect(box.isShown, "Coming back within the delay keeps the box")
        boxRegion.mouseExited(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: 600, y: 400)))
        #expect(await waitUntil { !box.isShown })
        await window.settle()
        #expect(window.region(WindowButtonsBoxView.regionIdentifier) == nil)
        #expect(window.buttonsHidden() == [true, true, true])

        // Expand sidebar is the last item of the rail.
        let railHeight = window.window.frame.height
        await window.click(at: CGPoint(x: PrismWindowLayout.gap + SidebarRail.width / 2, y: railHeight - PrismWindowLayout.gap - 32))
        #expect(model.showsSidebar, "Expand sidebar shows the sidebar again")
        await window.settle()
        #expect(window.buttonsShown() == [true, true, true])
        #expect(window.buttonFrame(.closeButton) == expanded, "The buttons are back in their AppKit place")
        try checkWindowButtons(in: window)
    }

    @Test func aWindowWithTheRailStartsWithoutTheBox() async throws {
        let environment = try await makeEnvironment()
        let model = WindowModel(environment: environment)
        model.showsSidebar = false
        let box = WindowButtonsBox(menuUnderPointer: { false })
        let window = TitleBarWindow(model: model, buttonsBox: box)
        defer { window.close() }
        await window.settle()
        #expect(!box.isShown)
        #expect(window.buttonsHidden() == [true, true, true])
        // Hidden buttons sit in the box already, so they never show in the AppKit place.
        let frame = WindowButtonsBoxView.frame(for: WindowButtonsVisibility.standardGroupSize)
        try checkButtonsCentered(in: window, box: frame)
    }

    /// The buttons sit inside `box` with the same padding on every side, take clicks there, and
    /// the box reaches past the rail over the start of the top bar.
    private func checkButtonsCentered(in window: TitleBarWindow, box: CGRect) throws {
        let close = try #require(window.buttonFrame(.closeButton))
        let miniaturize = try #require(window.buttonFrame(.miniaturizeButton))
        let zoom = try #require(window.buttonFrame(.zoomButton))
        #expect(box.minX == PrismWindowLayout.gap && box.minY == PrismWindowLayout.gap)
        #expect(box.height == SidebarRail.width)
        #expect(box.maxX > PrismWindowLayout.gap + SidebarRail.width + PrismWindowLayout.gap, "The box reaches over the top bar")
        let padding = close.minX - box.minX
        #expect(box.maxX - zoom.maxX == padding, "Leading \(padding), trailing \(box.maxX - zoom.maxX)")
        #expect(close.minY - box.minY == padding && box.maxY - close.maxY == padding, "Top \(close.minY - box.minY), bottom \(box.maxY - close.maxY)")
        #expect(close.midY == miniaturize.midY && miniaturize.midY == zoom.midY)
        for kind in WindowButtonsVisibility.kinds {
            let button = try #require(window.window.standardWindowButton(kind))
            let superview = try #require(button.superview)
            #expect(superview.bounds.contains(button.frame), "\(kind.rawValue) lies outside the title bar")
            if !button.isHidden {
                let frame = try #require(window.buttonFrame(kind))
                let hit = window.hitView(at: CGPoint(x: frame.midX, y: frame.midY))
                #expect(hit?.isDescendant(of: button) ?? false, "\(kind.rawValue) does not take clicks")
            }
        }
    }

    @Test func hiddenWindowButtonsStillZoomAndCloseTheWindow() async throws {
        let window = NSWindow(
            contentRect: CGRect(x: -30000, y: -30000, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFrontRegardless()
        let visibility = WindowButtonsVisibility()
        let reader = WindowButtonsReader.ReaderView(visibility: visibility)
        window.contentView?.addSubview(reader)
        visibility.setShown(false, animated: false)
        #expect(window.standardWindowButton(.closeButton)?.isHidden == true)
        let frame = window.frame
        window.performZoom(nil)
        #expect(window.frame != frame)
        window.performClose(nil)
        #expect(!window.isVisible)
    }

#if DEBUG
    @Test(arguments: [AppLanguage.russian, .english])
    func topBarsFitA940PointWindow(language: AppLanguage) async throws {
        let environment = try await makeEnvironment()
        let localizer = Localizer(language: language)
        let model = WindowModel(environment: environment)
        let observation = TopBarObservation()
        let root = MainWindow(model: model)
            .onPreferenceChange(TopBarPartsKey.self) { parts in
                MainActor.assumeIsolated { observation.parts = parts }
            }
        let size = CGSize(width: 940, height: 740)
        let window = TitleBarWindow(root, size: size, localizer: localizer) { $0.toolbarStyle = .unified }
        defer { window.close() }

        let folder = try await addFolder(
            environment, name: "Основные серверы приложений и баз данных для внутренней сети и региональных команд"
        )
        let host = try await addHost(environment, label: "Example", hostname: "192.0.2.1", folder: folder.id)
        _ = try await environment.forwards.create(NewForward(
            name: "Example", hostID: host.id, kind: .local,
            rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 15432, destinationHost: "localhost", destinationPort: 5432)]
        ))
        await environment.library.reload()

        // Routes, transfers and agents have no filter, so their bars have no leading part.
        // Transfers shows no action before a transfer finishes.
        func checkBar(_ screen: String) throws {
            if screen.hasPrefix("transfers"), observation.parts.isEmpty { return }
            let trailing = try #require(observation.parts.first { $0.part == .trailing }, "No top bar actions on \(screen)")
            let leading = observation.parts.first { $0.part == .leading }
            #expect(observation.parts.count == (leading == nil ? 1 : 2), "\(screen) shows \(observation.parts.count) top bar parts")
            #expect(trailing.presentation != .overflow, "\(screen) top bar overflows")
            #expect(trailing.frame.maxX <= size.width - PrismWindowLayout.gap + 1, "\(screen) top bar leaves the window")
            #expect(abs(trailing.frame.midY - (PrismWindowLayout.gap + PrismWindowLayout.barHeight / 2)) <= 1, "\(screen) top bar is off the button row")
            let sidebar = (model.showsSidebar ? SidebarPanel.width : SidebarRail.width) + PrismWindowLayout.gap
            if let leading {
                #expect(leading.frame.minX >= sidebar + PrismWindowLayout.gap - 1, "\(screen) top bar runs under the sidebar")
                #expect(leading.frame.maxX <= trailing.frame.minX, "\(screen) top bar parts overlap")
            } else {
                #expect(trailing.frame.minX >= sidebar + PrismWindowLayout.gap - 1, "\(screen) top bar runs under the sidebar")
            }
        }

        let screens: [SidebarItem] = [.home, .allHosts, .folder(folder.id), .forwards, .routes, .transfers, .aiAccess, .sessions]
        for showsSidebar in [true, false] {
            model.showsSidebar = showsSidebar
            for selection in screens {
                if selection == .sessions { model.showTerminal() } else { model.showLibrary(); model.selection = selection }
                await window.settle()
                try checkBar("\(selection), sidebar \(showsSidebar)")
                if selection == .home, let field = observation.parts.first(where: { $0.part == .leading }) {
                    let prompt = NSHostingView(rootView: QuickConnectView(window: model, isCompact: field.presentation != .expanded)
                        .environment(\.localizer, localizer)).fittingSize.width
                    #expect(field.frame.width >= prompt - 1, "The quick connect prompt is cut, sidebar \(showsSidebar)")
                }
            }
        }
    }
#endif

    private func checkWindowButtons(in window: TitleBarWindow) throws {
        let close = try #require(window.buttonFrame(.closeButton))
        let miniaturize = try #require(window.buttonFrame(.miniaturizeButton))
        let zoom = try #require(window.buttonFrame(.zoomButton))
        #expect(close.minX - PrismWindowLayout.gap >= 8)
        #expect(close.minX == close.minY)
        #expect(close.midY == miniaturize.midY && miniaturize.midY == zoom.midY)
        // Centered on the header row of the sidebar and on the top bar.
        #expect(close.midY == PrismWindowLayout.gap + PrismWindowLayout.barHeight / 2)
        #expect(zoom.maxX < SidebarPanel.width)
    }

    @Test func pageHeaderActionTakesClicks() async throws {
        let environment = try await makeEnvironment()
        let model = WindowModel(environment: environment)
        model.selection = .allHosts
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()

        // The search field starts the top bar, New host ends it.
        let row = PrismWindowLayout.gap + PrismWindowLayout.barHeight / 2
        await window.click(at: CGPoint(x: SidebarPanel.width + 2 * PrismWindowLayout.gap + 60, y: row))
        #expect(window.window.firstResponder is NSTextView)

        await window.click(at: CGPoint(x: 1280 - PrismWindowLayout.gap - 30, y: row))
        #expect(model.sheet != nil)
    }

    @Test func hostAddressCopiesWithoutOpeningASession() async throws {
        let pasteboard = FakePasteboard()
        let environment = try await makeEnvironment(pasteboard: pasteboard)
        let host = try await environment.hosts.create(NewHost(
            label: "Test host with a title longer than the list column", hostname: "198.51.100.192", port: 65535
        ))
        await environment.library.reload()
        environment.settings.homeLayout = .list
        let model = WindowModel(environment: environment)
        model.selection = .allHosts
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()

        // The first list row starts one gap below the top bar.
        await window.click(at: CGPoint(x: 800, y: PrismWindowLayout.gap * 2 + PrismWindowLayout.barHeight + 28))
        #expect(pasteboard.contents == "198.51.100.192:65535")
        #expect(environment.sessions.handles.isEmpty)
        #expect(host.listAddress == pasteboard.contents)
    }

    @Test func emptyHeaderDragsTheWindowAndDoubleClickZoomsIt() async throws {
        let environment = try await makeEnvironment()
        let window = TitleBarWindow(model: WindowModel(environment: environment))
        defer { window.close() }
        await window.settle()

        let emptyHeader = CGPoint(x: 700, y: 24)
        let hit = try #require(window.hitView(at: emptyHeader))
        hit.mouseDown(with: window.mouseEvent(.leftMouseDown, at: emptyHeader))
        #expect(window.window.dragRequests == 1)

        hit.mouseDown(with: window.mouseEvent(.leftMouseDown, at: emptyHeader, count: 2))
        #expect(window.window.zoomRequests == 1)
        #expect(window.window.dragRequests == 1)

        // The header row of the sidebar moves the window as well.
        let sidebarHeader = CGPoint(x: SidebarPanel.width - 20, y: 24)
        let sidebarHit = try #require(window.hitView(at: sidebarHeader))
        sidebarHit.mouseDown(with: window.mouseEvent(.leftMouseDown, at: sidebarHeader))
        #expect(window.window.dragRequests == 2)

        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window.window)
        await window.settle()
        #expect(hit.convert(hit.bounds, to: nil).maxY <= window.window.contentLayoutRect.maxY)
    }

    @Test func terminalTopBarControlsTakeClicks() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let model = WindowModel(environment: environment)
        let handle = model.openSession(.host(host.id))
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()
        #expect(model.showsTerminal)
        #expect(!handle.showsFiles)
        // The files toggle is the last control of the top bar.
        let files = CGPoint(x: 1280 - PrismWindowLayout.gap - PrismWindowLayout.barHeight / 2, y: PrismWindowLayout.gap + PrismWindowLayout.barHeight / 2)
        #expect(window.reachesContent(at: files))
        await window.click(at: files)
        #expect(handle.showsFiles)
        // Home is the first row of the sidebar beside the terminal.
        let home = CGPoint(x: PrismWindowLayout.gap + 60, y: PrismWindowLayout.gap + PrismWindowLayout.barHeight + 1 + 10 + 16)
        #expect(window.reachesContent(at: home))
        await window.click(at: home)
        #expect(!model.showsTerminal)
    }

    @Test func settingsWindowButtonsSitAsInTheMainWindow() async throws {
        let environment = try await makeEnvironment()
        let main = TitleBarWindow(model: WindowModel(environment: environment))
        defer { main.close() }
        let settings = TitleBarWindow(settings: environment)
        defer { settings.close() }
        await main.settle()
        await settings.settle()
        let expected = try #require(main.buttonFrame(.closeButton))
        let close = try #require(settings.buttonFrame(.closeButton))
        #expect(close == expected)
        // Inside the sidebar panel, which starts at the window panel inset.
        #expect(close.minX >= PrismRadius.windowPanelInset && close.minY >= PrismRadius.windowPanelInset)

        for point in [CGPoint(x: 120, y: 20), CGPoint(x: 400, y: 26), CGPoint(x: 900, y: 26)] {
            let view = try #require(settings.hitView(at: point))
            #expect(view.mouseDownCanMoveWindow, "\(type(of: view)) at \(point)")
        }
        // The search field below the strip still takes clicks.
        #expect(settings.reachesContent(at: CGPoint(x: 110, y: 72)))
    }
}

@Suite("Window button box")
struct WindowButtonsBoxStateTests {
    @Test func theLogoShowsTheBoxAndTheBoxKeepsIt() {
        var state = WindowButtonsBoxState()
        #expect(state.handle(.pointerEnteredBox) == nil)
        #expect(!state.isShown, "A hidden box is no hover area")
        _ = state.handle(.pointerEnteredLogo)
        #expect(state.isShown && state.isPointerInside)
        // Moving from the logo to the zoom button stays inside the box.
        _ = state.handle(.pointerEnteredBox)
        #expect(state.isShown && state.pendingLeave == nil)
    }

    @Test func leavingStartsADelayThatComingBackCancels() throws {
        var state = WindowButtonsBoxState()
        _ = state.handle(.pointerEnteredLogo)
        let firstLeave = state.handle(.pointerExitedBox)
        let first = try #require(firstLeave)
        #expect(state.isShown)
        _ = state.handle(.pointerEnteredBox)
        _ = state.handle(.leaveDelayElapsed(first))
        #expect(state.isShown, "A delay that was cancelled does not hide the box")
        let secondLeave = state.handle(.pointerExitedBox)
        let second = try #require(secondLeave)
        #expect(second != first)
        _ = state.handle(.leaveDelayElapsed(first))
        #expect(state.isShown, "Only the latest delay counts")
        _ = state.handle(.leaveDelayElapsed(second))
        #expect(!state.isShown)
    }

    @Test func anOpenMenuKeepsTheBox() throws {
        var state = WindowButtonsBoxState()
        _ = state.handle(.pointerEnteredLogo)
        let exitLeave = state.handle(.pointerExitedBox)
        let leave = try #require(exitLeave)
        _ = state.handle(.menuOpened)
        _ = state.handle(.leaveDelayElapsed(leave))
        #expect(state.isShown && state.isMenuOpen)
        #expect(state.handle(.pointerExitedBox) == nil, "No delay runs while the menu is open")
        let closeLeave = state.handle(.menuClosed)
        let closed = try #require(closeLeave, "Closing the menu outside the box starts the delay")
        _ = state.handle(.leaveDelayElapsed(closed))
        #expect(!state.isShown)

        _ = state.handle(.menuOpened)
        #expect(!state.isMenuOpen, "A menu elsewhere does not show the box")
        _ = state.handle(.pointerEnteredLogo)
        _ = state.handle(.menuOpened)
        #expect(state.handle(.menuClosed) == nil, "The pointer is still inside the box")
        #expect(state.isShown)
    }

    @Test func focusShowsTheBoxAndEscapeOrLeavingHidesIt() {
        var state = WindowButtonsBoxState()
        _ = state.handle(.focusGained)
        #expect(state.isShown)
        _ = state.handle(.pointerEnteredBox)
        #expect(state.handle(.pointerExitedBox) == nil, "Focus keeps the box without a delay")
        #expect(state.isShown)
        _ = state.handle(.escape)
        #expect(!state.isShown && state.isFocused)
        _ = state.handle(.focusLost)
        #expect(!state.isShown)
        _ = state.handle(.focusGained)
        _ = state.handle(.focusLost)
        #expect(!state.isShown, "Focus leaving hides the box at once")
        _ = state.handle(.pointerEnteredLogo)
        _ = state.handle(.reset)
        #expect(state == WindowButtonsBoxState() || (!state.isShown && !state.isPointerInside && !state.isFocused))
    }
}

/// Polls `condition` until it holds or `timeout` runs out; a loaded test run can delay the
/// main actor by more than a second.
@MainActor
func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

@MainActor
@Suite("Window button box timing", .serialized)
struct WindowButtonsBoxTimingTests {
    @Test func theBoxHidesAfterTheLeaveDelay() async throws {
        let box = WindowButtonsBox(leaveDelay: .milliseconds(80), menuUnderPointer: { false })
        box.send(.pointerEnteredLogo)
        box.send(.pointerExitedBox)
        #expect(box.isShown)
        #expect(await waitUntil { !box.isShown })
    }

    @Test func aTrackingMenuKeepsTheBoxUntilItCloses() async throws {
        let box = WindowButtonsBox(leaveDelay: .milliseconds(80), menuUnderPointer: { false })
        let menu = NSMenu()
        box.send(.pointerEnteredLogo)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        box.send(.pointerExitedBox)
        try await Task.sleep(for: .milliseconds(300))
        #expect(box.isShown && box.state.isMenuOpen)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(box.isShown)
        #expect(await waitUntil { !box.isShown })
    }

    @Test func aMenuUnderThePointerKeepsTheBox() async throws {
        final class Flag { var value = true }
        let menu = Flag()
        let box = WindowButtonsBox(leaveDelay: .milliseconds(80), menuUnderPointer: { menu.value })
        box.send(.pointerEnteredLogo)
        box.send(.pointerExitedBox)
        try await Task.sleep(for: .milliseconds(300))
        #expect(box.isShown)
        menu.value = false
        #expect(await waitUntil { !box.isShown })
    }
}
