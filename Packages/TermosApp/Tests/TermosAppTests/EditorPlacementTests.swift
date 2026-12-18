import Testing
@testable import TermosApp

struct EditorPlacementTests {
    private let sidebar: Double = 256

    @Test(arguments: [900.0, 940, 1100])
    func narrowWindowsCoverTheList(width: Double) {
        #expect(EditorPlacement.of(windowWidth: width, sidebarWidth: sidebar) == .over)
    }

    @Test func wideWindowsKeepTheListBesideTheEditor() {
        #expect(EditorPlacement.of(windowWidth: 1300, sidebarWidth: sidebar) == .beside)
    }

    @Test func hidingTheSidebarGivesTheListRoom() {
        #expect(EditorPlacement.of(windowWidth: 1000, sidebarWidth: 0) == .beside)
    }
}
