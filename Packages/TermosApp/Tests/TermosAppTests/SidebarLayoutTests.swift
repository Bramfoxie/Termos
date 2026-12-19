#if DEBUG
import AppKit
import SwiftUI
import TermosDesign
import TermosStore
import Testing

@testable import TermosApp

@MainActor
private final class SidebarFrames {
    var items: [SidebarItemFrame] = []

    func item(_ title: String) throws -> SidebarItemFrame {
        try #require(items.first { $0.title == title }, "No sidebar item \(title)")
    }
}

@MainActor
@Suite("Sidebar layout", .serialized, .removesDefaultsSuites)
struct SidebarLayoutTests {
    private static let size = CGSize(width: 1300, height: 820)

    private func open(_ model: WindowModel, language: AppLanguage, frames: SidebarFrames) -> TitleBarWindow {
        let root = MainWindow(model: model)
            .onPreferenceChange(SidebarItemFramesKey.self) { items in
                MainActor.assumeIsolated { frames.items = items }
            }
        return TitleBarWindow(root, size: Self.size, localizer: Localizer(language: language)) { $0.toolbarStyle = .unified }
    }

    @Test(arguments: [AppLanguage.english, .russian])
    func settingsAndCollapseAreSidebarRowsAtTheBottom(language: AppLanguage) async throws {
        let environment = try await makeEnvironment()
        _ = try await addFolder(environment, name: "Example")
        let l = Localizer(language: language)
        let model = WindowModel(environment: environment)
        let frames = SidebarFrames()
        let window = open(model, language: language, frames: frames)
        defer { window.close() }
        await window.settle()

        let home = try frames.item(l(.sidebarHome))
        let settings = try frames.item(l(.sidebarSettings))
        let collapse = try frames.item(l(.sidebarCollapse))
        for row in [settings, collapse] {
            #expect(row.kind == .row, "\(row.title) is drawn by SidebarRow")
            #expect(row.frame.minX == home.frame.minX && row.frame.width == home.frame.width, "\(row.title) has the insets of the menu rows")
            #expect(row.frame.height == home.frame.height)
            #expect(!row.isSelected)
        }
        #expect(collapse.frame.minY >= settings.frame.maxY, "Collapse sidebar comes after Settings")
        let lowest = frames.items.filter { $0.title != collapse.title }.map(\.frame.maxY).max() ?? 0
        #expect(collapse.frame.minY >= lowest, "Collapse sidebar is the last row")
        // The bottom group has the insets of the other groups.
        #expect(Self.size.height - PrismWindowLayout.gap - collapse.frame.maxY == 10)
        #expect(settings.frame.minY - home.frame.minY > 200, "The footer sits at the bottom, under the folders")

        // Settings is an action: no screen selection marks it.
        for selection: SidebarItem in [.home, .allHosts, .aiAccess] {
            model.selection = selection
            await window.settle()
            #expect(try !frames.item(l(.sidebarSettings)).isSelected)
        }
    }

    @Test(arguments: [AppLanguage.english, .russian])
    func railItemsShareOneVerticalAxis(language: AppLanguage) async throws {
        let environment = try await makeEnvironment()
        let folder = try await addFolder(environment, name: "Example")
        _ = try await addFolder(environment, name: "Second")
        let l = Localizer(language: language)
        let model = WindowModel(environment: environment)
        model.showsSidebar = false
        model.selection = .folder(folder.id)
        let frames = SidebarFrames()
        let window = open(model, language: language, frames: frames)
        defer { window.close() }
        await window.settle()

        let axis = PrismWindowLayout.gap + SidebarRail.width / 2
        let items = frames.items
        // Six screens, all hosts, two folders, new folder, settings and expand.
        #expect(items.count == 12)
        for item in items {
            #expect(item.kind == .railButton, "\(item.title) is a rail button")
            #expect(item.frame.midX == axis, "\(item.title) is centered at \(item.frame.midX), not \(axis)")
            #expect(item.frame.width == SidebarRail.tile && item.frame.height == PrismWindowLayout.sidebarRow)
        }
        #expect(items.filter(\.isSelected).map(\.title) == ["Example"])
        let expand = try frames.item(l(.sidebarExpand))
        let settings = try frames.item(l(.sidebarSettings))
        let lowest = items.filter { $0.title != expand.title }.map(\.frame.maxY).max() ?? 0
        #expect(expand.frame.minY >= lowest, "Expand is the last item")
        #expect(expand.frame.minY - settings.frame.maxY == PrismWindowLayout.sidebarRowSpacing, "Settings sits right above expand")
    }
}
#endif
