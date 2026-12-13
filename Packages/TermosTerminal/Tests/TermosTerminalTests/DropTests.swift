import AppKit
import Testing
@testable import TermosTerminal

@MainActor
struct DropTests {
    @Test func theDelegateReceivesEachPhaseAndControlsAcceptance() {
        let session = TerminalSession(io: ScriptIO())
        defer { session.dispose() }
        let view = session.terminalView
        let urls = [URL(filePath: "/first"), URL(filePath: "/second")]
        let drag = FileDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        #expect(drag.draggingPasteboard.writeObjects(urls.map { $0 as NSURL }))
        var delivered: [URL] = []
        session.onDropURLs = { delivered = $0 }
        let delegate = DropDelegate()
        session.dropDelegate = delegate

        #expect(view.draggingEntered(drag) == [])
        #expect(view.draggingUpdated(drag) == .copy)
        view.draggingExited(drag)
        #expect(view.draggingEntered(drag) == [])
        #expect(!view.performDragOperation(drag))
        delegate.acceptDrop = true
        #expect(view.performDragOperation(drag))
        #expect(delegate.events == ["enter", "update", "exit", "enter", "drop", "drop"])
        #expect(delegate.received == Array(repeating: urls, count: 5))
        #expect(delivered.isEmpty)

        session.dropDelegate = nil
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.draggingUpdated(drag) == .copy)
        #expect(view.performDragOperation(drag))
        #expect(delivered == urls)
    }
}

@MainActor
private final class DropDelegate: TerminalDropDelegate {
    var events: [String] = []
    var received: [[URL]] = []
    var acceptDrop = false

    func terminalDragEntered(_ urls: [URL]) -> NSDragOperation {
        events.append("enter")
        received.append(urls)
        return []
    }

    func terminalDragUpdated(_ urls: [URL]) -> NSDragOperation {
        events.append("update")
        received.append(urls)
        return .copy
    }

    func terminalDragExited() {
        events.append("exit")
    }

    func terminalPerformDrop(_ urls: [URL]) -> Bool {
        events.append("drop")
        received.append(urls)
        return acceptDrop
    }
}

@MainActor
private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow? = nil
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 0
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}

    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
        classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
