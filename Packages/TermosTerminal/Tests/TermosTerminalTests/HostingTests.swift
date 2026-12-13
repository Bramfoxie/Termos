import AppKit
import Testing
@testable import TermosTerminal

@MainActor struct HostingTests {
    @Test func largeWindowLayout() {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let wrapper = TerminalView(session: session, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        let box = PaddedContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        wrapper.bind(box, coordinator: coordinator)
        let initial = session.dimensions

        box.setFrameSize(NSSize(width: 3072, height: 1728))
        box.layoutSubtreeIfNeeded()
        let padding = session.appearance.padding
        #expect(session.terminalView.frame == box.bounds.insetBy(dx: padding, dy: padding))
        #expect(session.dimensions.cols > initial.cols * 4)
        #expect(session.dimensions.rows > initial.rows * 4)
        #expect(session.dimensions.cols == session.cols)
        #expect(session.dimensions.rows == session.rows)
    }

    @Test func rebind() async throws {
        let first = ScriptIO()
        let second = ScriptIO()
        let a = TerminalSession(io: first)
        let b = TerminalSession(io: second)
        defer { a.dispose(); b.dispose() }
        let box = PaddedContainer(frame: NSRect(x: 5, y: 8, width: 980, height: 600))
        let frame = box.frame
        var focus: [ObjectIdentifier] = []
        box.requestFocus = { focus.append(ObjectIdentifier($0)) }
        var wrapper = TerminalView(session: a, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        wrapper.bind(box, coordinator: coordinator)
        wrapper.wantsFocus = true
        wrapper.bind(box, coordinator: coordinator)
        wrapper.bind(box, coordinator: coordinator)
        (box.hostedView as? TermosTerminalView)?.send(txt: "A")
        wrapper.session = b
        wrapper.bind(box, coordinator: coordinator)
        (box.hostedView as? TermosTerminalView)?.send(txt: "B")
        try await until { !first.sent.isEmpty && !second.sent.isEmpty }
        #expect(first.sent == Data("A".utf8))
        #expect(second.sent == Data("B".utf8))
        #expect(focus == [ObjectIdentifier(a.terminalView), ObjectIdentifier(b.terminalView)])
        #expect(a.terminalView.isHidden && a.terminalView.superview == nil)
        #expect(!b.terminalView.isHidden)
        #expect(box.frame == frame)
        #expect(b.terminalView.frame == box.bounds)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil,
            characters: "+", charactersIgnoringModifiers: "=", isARepeat: false, keyCode: 24))
        #expect(!coordinator.route(event, responder: a.terminalView))
        let field = NSTextView()
        b.terminalView.addSubview(field)
        #expect(!coordinator.route(event, responder: field))
        #expect(coordinator.route(event, responder: b.terminalView))
        #expect(b.appearance.fontSize == a.appearance.fontSize + 1)
    }

    @Test func hiddenFeeds() async throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        session.setViewVisible(true)
        session.unseenTracker.noteFeed()
        session.setViewVisible(false)
        session.unseenTracker.noteFeed()
        session.setViewVisible(true)
        session.setViewVisible(false)
        await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
        #expect(!session.hasUnseenOutput)
        session.setViewVisible(true)
        session.unseenTracker.noteFeed()
        session.setViewVisible(false)
        session.unseenTracker.noteFeed()
        try await until { await session.hasUnseenOutput }
        session.setViewVisible(true)
        #expect(!session.hasUnseenOutput)
    }

    @Test func theHostCanShareZoomAcrossShortcutsAndMenuCommands() throws {
        let session = TerminalSession(io: ScriptIO(), appearance: TerminalAppearance(fontSize: 16))
        defer { session.dispose() }
        let wrapper = TerminalView(session: session, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        let box = PaddedContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        wrapper.bind(box, coordinator: coordinator)
        var zoom: CGFloat = 0
        session.onZoomRequest = { [weak session] action in
            switch action {
            case .zoomIn: zoom += 1
            case .zoomOut: zoom -= 1
            case .reset: zoom = 0
            }
            session?.currentZoom = zoom
        }
        session.zoomIn()
        session.zoomIn()
        session.zoomOut()
        #expect(zoom == 1)
        #expect(session.currentZoom == 1)
        #expect(session.appearance.fontSize == 17)

        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "0", charactersIgnoringModifiers: "0", isARepeat: false, keyCode: 29))
        #expect(coordinator.route(event, responder: session.terminalView))
        #expect(zoom == 0)
        #expect(session.currentZoom == 0)
        #expect(session.appearance.fontSize == 16)
    }

    @Test func focusFollowsTheWindowBecomingKey() async throws {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: true)
        let box = PaddedContainer(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let wrapper = TerminalView(session: session, wantsFocus: true)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        var requests = 0
        box.requestFocus = { _ in requests += 1 }
        wrapper.bind(box, coordinator: coordinator)
        let afterBind = requests

        window.contentView = box
        #expect(requests == afterBind + 1)

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        for _ in 0..<1000 where requests != afterBind + 2 {
            await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
        }
        #expect(requests == afterBind + 2)

        box.wantsFocus = false
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
        #expect(requests == afterBind + 2)

        box.wantsFocus = true
        window.contentView = NSView()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await withCheckedContinuation { reply in DispatchQueue.main.async { reply.resume() } }
        #expect(requests == afterBind + 2)
    }

    @Test func outputIsParsedWhileTheWindowIsOccluded() async throws {
        let io = ScriptIO([Data("while hidden".utf8)])
        let session = TerminalSession(io: io)
        defer { session.dispose() }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: true)
        let box = PaddedContainer(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let wrapper = TerminalView(session: session, wantsFocus: false)
        let coordinator = wrapper.makeCoordinator()
        defer { coordinator.detach() }
        window.contentView = box
        wrapper.bind(box, coordinator: coordinator)
        #expect(!window.occlusionState.contains(.visible))

        try await until { await session.visibleRows.joined().contains("while hidden") }
        #expect(session.terminalView.window === window)
    }
}
