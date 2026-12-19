import AppKit
import SwiftUI
import TermosDesign
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

private final class OffscreenTestWindow: NSWindow {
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
private final class TitleBoundsObservation {
    var values: [ScreenTitleBounds] = []
}
#endif

/// A window as the app shows it: full size content under a transparent title bar.
@MainActor
private final class TitleBarWindow {
    let window: OffscreenTestWindow
    let host: NSView

    /// The main window, with the unified toolbar its scene asks for.
    convenience init(model: WindowModel) {
        self.init(MainWindow(model: model), size: CGSize(width: 1280, height: 820)) { $0.toolbarStyle = .unified }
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

    /// The pointer region over the logo of the sidebar rail.
    func pointerRegion() -> PointerRegion.RegionView? {
        func find(_ view: NSView) -> PointerRegion.RegionView? {
            if let region = view as? PointerRegion.RegionView { return region }
            for subview in view.subviews { if let found = find(subview) { return found } }
            return nil
        }
        return find(host)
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

    @Test func theRailShowsTheWindowButtonsOnlyOverItsLogo() async throws {
        let environment = try await makeEnvironment()
        let model = WindowModel(environment: environment)
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()
        let expanded = try #require(window.buttonFrame(.closeButton))
        let height = window.window.frame.height
        // The collapse button fills the bottom row of the sidebar, beside the settings button.
        await window.click(at: CGPoint(x: PrismWindowLayout.gap + 60, y: height - PrismWindowLayout.gap - 28))
        try #require(!model.showsSidebar, "The collapse button hides the sidebar")
        await window.settle()
        #expect(window.buttonsShown() == [false, false, false])
        #expect(window.buttonFrame(.closeButton) == expanded, "The buttons keep their AppKit place")

        let region = try #require(window.pointerRegion(), "No pointer region over the logo")
        let regionFrame = region.convert(region.bounds, to: nil)
        let zoom = try #require(window.buttonFrame(.zoomButton))
        let close = try #require(window.buttonFrame(.closeButton))
        let regionTop = height - regionFrame.maxY
        #expect(regionFrame.minX <= close.minX && regionFrame.maxX >= zoom.maxX)
        #expect(regionTop <= close.minY && regionTop + regionFrame.height >= close.maxY)
        // The top bar starts after the zoom button, so the shown buttons cover no control.
        #expect(PrismWindowLayout.gap + SidebarRail.width + PrismWindowLayout.gap >= zoom.maxX)

        region.mouseEntered(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: close.midX, y: close.midY)))
        await window.settle()
        #expect(window.buttonsShown() == [true, true, true])
        region.mouseExited(with: window.mouseEvent(.mouseMoved, at: CGPoint(x: 300, y: 300)))
        await window.settle()
        #expect(window.buttonsShown() == [false, false, false])

        // The expand button is the last tile of the rail.
        await window.click(at: CGPoint(x: PrismWindowLayout.gap + SidebarRail.width / 2, y: height - PrismWindowLayout.gap - 28))
        #expect(model.showsSidebar, "The expand button shows the sidebar again")
        await window.settle()
        #expect(window.buttonsShown() == [true, true, true])
        try checkWindowButtons(in: window)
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
    func pageTitlesFitA940PointWindow(language: AppLanguage) async throws {
        let environment = try await makeEnvironment()
        let localizer = Localizer(language: language)
        let model = WindowModel(environment: environment)
        let titles = TitleBoundsObservation()
        let root = MainWindow(model: model)
            .onPreferenceChange(ScreenTitleBoundsKey.self) { bounds in
                MainActor.assumeIsolated { titles.values = bounds }
            }
        let size = CGSize(width: 940, height: 740)
        let window = TitleBarWindow(root, size: size, localizer: localizer) { $0.toolbarStyle = .unified }
        defer { window.close() }
        await window.settle()

        func checkTitle(_ title: String) throws {
            try #require(titles.values.count == 1)
            let frame = try #require(titles.values.first { $0.title == title }?.frame, "Missing bounds for \(title)")
            let fullWidth = NSHostingView(rootView: Text(verbatim: title).prismText(.title).fixedSize()).fittingSize.width
            #expect(frame.width >= fullWidth - 1, "Truncated title: \(title)")
            #expect(frame.maxX <= size.width - PrismRadius.windowPanelInset + 1, "Title extends outside the page: \(title)")
        }

        try checkTitle(localizer(.homeTitle))

        let folder = try await addFolder(environment, name: "Production")
        let mediumFolder = try await addFolder(environment, name: "Основные серверы")
        let longFolder = try await addFolder(
            environment, name: "Основные серверы приложений и баз данных для внутренней сети и региональных команд"
        )
        let host = try await addHost(environment, label: "Example", hostname: "192.0.2.1", folder: folder.id)
        _ = try await environment.forwards.create(NewForward(
            name: "Example", hostID: host.id, kind: .local,
            rules: [ForwardRule(bindAddress: "127.0.0.1", listenPort: 15432, destinationHost: "localhost", destinationPort: 5432)]
        ))
        await environment.library.reload()

        let screens: [(SidebarItem, String)] = [
            (.home, localizer(.homeTitle)), (.allHosts, localizer(.sidebarAllHosts)), (.folder(folder.id), folder.name),
            (.forwards, localizer(.sidebarForwards)),
            (.routes, localizer(.sidebarRoutes)), (.transfers, localizer(.sidebarTransfers)), (.aiAccess, localizer(.sidebarAgents)),
        ]
        for (selection, title) in screens {
            model.selection = selection
            await window.settle()
            try checkTitle(title)
        }

        model.selection = .folder(mediumFolder.id)
        await window.settle()
        try checkTitle(mediumFolder.name)
        let medium = try #require(titles.values.first { $0.title == mediumFolder.name })
        #expect(medium.presentation == .compactSearch)

        model.selection = .folder(longFolder.id)
        await window.settle()
        try #require(titles.values.count == 1)
        let long = try #require(titles.values.first { $0.title == longFolder.name })
        #expect(long.presentation == .icons)
        #expect(long.frame.height > PrismTextStyle.title.size * 1.5)
        #expect(long.frame.maxX <= size.width - PrismRadius.windowPanelInset + 1)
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

        await window.click(at: CGPoint(x: 1000, y: 22))
        #expect(window.window.firstResponder is NSTextView)

        await window.click(at: CGPoint(x: 1225, y: 22))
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

        await window.click(at: CGPoint(x: 800, y: 109))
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
