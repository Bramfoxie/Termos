import AppKit
import SwiftUI
import Testing

@testable import TermosApp

@MainActor
private final class FakeFilePanel: FilePanel {
    private(set) var parent: NSWindow?

    func show(sheetOf window: NSWindow?, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        parent = window
        completion(.cancel)
    }
}

@MainActor
@Suite("File panels")
struct FilePanelTests {
    @Test func panelsAreSheetsOfTheWindowTheViewIsIn() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = HostWindow()
        let content = NSHostingView(rootView: Color.clear.background(HostWindowReader(host: host)))
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        #expect(await eventually { host.window === window })
        let panel = FakeFilePanel()
        var response: NSApplication.ModalResponse?
        host.present(panel) { response = $0 }
        #expect(panel.parent === window)
        #expect(response == .cancel)
        window.contentView = nil
        #expect(await eventually { host.window == nil })
    }
}
