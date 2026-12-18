import AppKit
import ScreenCaptureKit
import SwiftUI
import TermosDesign

public enum GallerySnapshotError: Error, CustomStringConvertible {
    case renderFailed(String)
    case encodeFailed(String)

    public var description: String {
        switch self {
        case .renderFailed(let name): "could not render \(name)"
        case .encodeFailed(let name): "could not encode \(name) as PNG"
        }
    }
}

/// Writes a PNG of every gallery page in light and dark appearance.
public enum GallerySnapshot {
    public enum Method: String, Sendable {
        /// The page is shown in a borderless window behind other windows and captured with ScreenCaptureKit.
        /// Text fields and other AppKit-backed controls render as in the app.
        case window
        /// ImageRenderer. Needs no screen recording permission, but draws AppKit-backed
        /// controls such as text fields as placeholders.
        case renderer
    }

    public struct Result: Sendable {
        public var files: [URL]
        public var method: Method
    }

    /// The file names `write(to:)` produces, in order.
    @MainActor public static func fileNames(for pages: [GalleryPage] = GalleryCatalog.pages) -> [String] {
        pages.flatMap { page in
            ["light", "dark"].map { "\(page.id)-\($0).png" }
        }
    }

    /// Tries window capture first and falls back to ImageRenderer for the whole run when
    /// ScreenCaptureKit is not available, for example without screen recording permission.
    @MainActor
    public static func write(
        to directory: URL,
        pages: [GalleryPage] = GalleryCatalog.pages,
        scale: CGFloat = 2,
        preferred: Method = .window
    ) async throws -> Result {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var method = preferred
        var written: [URL] = []
        for page in pages {
            for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let fileName = "\(page.id)-\(name).png"
                var image: CGImage?
                if method == .window {
                    image = try? await captureWindow(page: page, colorScheme: scheme, scale: scale)
                    if image == nil { method = .renderer }
                }
                if image == nil {
                    image = render(page: page, colorScheme: scheme, scale: scale)
                }
                guard let image else { throw GallerySnapshotError.renderFailed(fileName) }
                let rep = NSBitmapImageRep(cgImage: image)
                guard let data = rep.representation(using: .png, properties: [:]) else {
                    throw GallerySnapshotError.encodeFailed(fileName)
                }
                let url = directory.appending(path: fileName)
                try data.write(to: url)
                written.append(url)
            }
        }
        return Result(files: written, method: method)
    }

    @MainActor
    static func render(page: GalleryPage, colorScheme: ColorScheme, scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: page.view(colorScheme: colorScheme))
        renderer.scale = scale
        renderer.proposedSize = ProposedViewSize(width: page.width, height: page.fixedHeight)
        return renderer.cgImage
    }

    @MainActor
    static func captureWindow(page: GalleryPage, colorScheme: ColorScheme, scale: CGFloat) async throws -> CGImage? {
        // The window sits under the real pointer; without hit testing no hover state shows.
        let root = page.view(colorScheme: colorScheme).allowsHitTesting(false)
        let host = NSHostingView(rootView: root)
        let fitting = host.fittingSize
        let size = CGSize(width: page.width, height: page.fixedHeight ?? fitting.height)
        // ScreenCaptureKit cannot capture a window placed off every screen. The window sits on
        // the main screen behind all other windows of its level instead.
        let origin = NSScreen.main?.frame.origin ?? .zero
        let frame = CGRect(origin: origin, size: size)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrame(frame, display: true)
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))

        // The hosting view can change the window height after laying out its AppKit controls.
        var match: SCWindow?
        var previousSize: CGSize?
        for _ in 0..<10 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let found = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) {
                if found.frame.size == previousSize {
                    match = found
                    break
                }
                previousSize = found.frame.size
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        guard let scWindow = match else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(scWindow.frame.width * scale)
        configuration.height = Int(scWindow.frame.height * scale)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }
}
