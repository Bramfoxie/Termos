import AppKit
import SwiftUI
import TermosDesign
import TermosSSH
import TermosStore
import Testing

@testable import TermosApp

private final class OffscreenTestWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// A window as the app shows it: full size content under a transparent title bar.
@MainActor
private final class TitleBarWindow {
    let window: NSWindow
    let host: NSView

    /// The main window, with the unified toolbar its scene asks for.
    convenience init(model: WindowModel) {
        self.init(MainWindow(model: model), size: CGSize(width: 1280, height: 820)) { $0.toolbarStyle = .unified }
    }

    /// The settings window, set up as the app sets it up.
    convenience init(settings environment: AppEnvironment) {
        self.init(SettingsWindow(environment: environment), size: CGSize(width: 940, height: 680), configure: AuxiliaryWindowPlacer.configure)
    }

    init(_ root: some View, size: CGSize, configure: (NSWindow) -> Void) {
        window = OffscreenTestWindow(
            contentRect: CGRect(origin: CGPoint(x: -30000, y: -30000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.titlebarAppearsTransparent = true
        configure(window)
        let hosting = NSHostingView(rootView: root.environment(\.localizer, Localizer(language: .english)))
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
        let location = CGPoint(x: point.x, y: window.frame.height - point.y)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        window.sendEvent(event(.leftMouseDown))
        window.sendEvent(event(.leftMouseUp))
        await settle()
    }

    /// The frame of a window button, in points from the top leading window corner.
    func buttonFrame(_ kind: NSWindow.ButtonType) -> CGRect? {
        guard let button = window.standardWindowButton(kind), let superview = button.superview else { return nil }
        let frame = superview.convert(button.frame, to: nil)
        return CGRect(x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
    }

    func close() {
        window.contentView = nil
        window.close()
    }
}

@MainActor
@Suite("Title bar hit testing", .removesDefaultsSuites)
struct TitleBarHitTests {
    private static let navigationStrip = stride(from: 90.0, through: 150.0, by: 1.0).map { CGPoint(x: $0, y: 26) }

    @Test func sidebarToggleTakesClicksInBothStates() async throws {
        let environment = try await makeEnvironment()
        let model = WindowModel(environment: environment)
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()
        #expect(model.showsSidebar)
        let sidebar = CGPoint(x: SidebarPanel.inset + SidebarPanel.width - 25, y: 30)
        #expect(window.reachesContent(at: sidebar))
        await window.click(at: sidebar)
        try #require(!model.showsSidebar, "A click inside the sidebar hides it")

        let hidden = try #require(window.firstToolbarItemSpan(in: Self.navigationStrip), "No control beside the window buttons")
        let zoom = try #require(window.buttonFrame(.zoomButton))
        #expect(hidden.lowerBound > zoom.maxX)
        #expect(hidden.upperBound < sidebar.x)
        await window.click(at: CGPoint(x: (hidden.lowerBound + hidden.upperBound) / 2, y: 26))
        #expect(model.showsSidebar, "The toggle shows the sidebar again")
        await window.click(at: sidebar)
        #expect(!model.showsSidebar)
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

    @Test func emptyTitleBarStillMovesTheWindow() async throws {
        let environment = try await makeEnvironment()
        let window = TitleBarWindow(model: WindowModel(environment: environment))
        defer { window.close() }
        await window.settle()
        for point in [CGPoint(x: 400, y: 20), CGPoint(x: 700, y: 26)] {
            let view = try #require(window.hitView(at: point))
            #expect(view.mouseDownCanMoveWindow, "\(type(of: view)) at \(point)")
        }
    }

    @Test func terminalTitleBarControlsTakeClicks() async throws {
        let environment = try await makeEnvironment()
        let host = try await addHost(environment, label: "api-eu-1")
        let model = WindowModel(environment: environment)
        let handle = model.openSession(.host(host.id))
        let window = TitleBarWindow(model: model)
        defer { window.close() }
        await window.settle()
        #expect(model.showsTerminal)
        #expect(!handle.showsFiles)
        // The files toggle is the last control of the bar: 16 points from the edge, 30 wide.
        let files = CGPoint(x: 1280 - 16 - 15, y: 26)
        #expect(window.reachesContent(at: files))
        await window.click(at: files)
        #expect(handle.showsFiles)
        // The home button follows the 84 point room for the window buttons.
        let home = CGPoint(x: 84 + 15, y: 26)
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
