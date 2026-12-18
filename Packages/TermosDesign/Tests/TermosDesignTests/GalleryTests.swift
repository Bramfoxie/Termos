import AppKit
import Foundation
import Testing
import TermosDesignGallery

@Suite("Gallery")
@MainActor
struct GalleryTests {
    @Test("The catalog holds every token page, component page and sample screen")
    func pages() {
        let ids = GalleryCatalog.pages.map(\.id)
        #expect(Set(ids).count == ids.count)
        for id in ["tokens-color", "tokens-type", "identity", "glass", "buttons", "navigation", "inputs", "feedback", "confirmation", "agent", "home", "terminal", "editor"] {
            #expect(ids.contains(id), "\(id)")
        }
    }

    @Test("Snapshot mode writes a PNG of every page in both appearances")
    func snapshotWritesAllFiles() async throws {
        // The renderer method needs no screen recording permission, so it runs anywhere.
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "termos-design-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await GallerySnapshot.write(to: directory, scale: 1, preferred: .renderer)

        let expected = GallerySnapshot.fileNames()
        #expect(expected.count == GalleryCatalog.pages.count * 2)
        #expect(result.files.map(\.lastPathComponent) == expected)
        for name in expected {
            let url = directory.appending(path: name)
            let image = NSImage(contentsOf: url)
            #expect(image != nil, "\(name)")
            #expect((image?.size.width ?? 0) >= 1000, "\(name)")
        }
    }
}
