import AppKit
import SwiftUI

/// Resizes the hosting window once to `--termos-window-size`. `defaultSize` loses to the
/// frame AppKit saved from an earlier run, so screenshots would otherwise vary in size.
struct LaunchWindowSize: NSViewRepresentable {
    let size: CGSize?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        guard let size else { return view }
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            var frame = window.frame
            frame.origin.y += frame.height - size.height
            frame.size = size
            window.setFrame(frame, display: true)
            window.center()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
