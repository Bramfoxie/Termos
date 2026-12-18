import AppKit
import SwiftUI

/// An open or save panel. Tests pass a fake: a real panel stops the test runner's run loop.
@MainActor
protocol FilePanel {
    /// Shows the panel as a sheet of `window`, or on its own without one.
    func show(sheetOf window: NSWindow?, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void)
}

extension NSSavePanel: FilePanel {
    func show(sheetOf window: NSWindow?, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        guard let window else {
            begin { response in MainActor.assumeIsolated { completion(response) } }
            return
        }
        beginSheetModal(for: window) { response in MainActor.assumeIsolated { completion(response) } }
    }
}

/// The window a view is in, so that open and save panels become its sheets.
@MainActor
final class HostWindow {
    fileprivate(set) weak var window: NSWindow?

    func present(_ panel: some FilePanel, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        panel.show(sheetOf: window, completion: completion)
    }
}

/// Keeps `host` pointed at the window of the view it is a background of.
struct HostWindowReader: NSViewRepresentable {
    let host: HostWindow

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(host: host)
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        let host: HostWindow

        init(host: HostWindow) {
            self.host = host
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            host.window = window
        }
    }
}
